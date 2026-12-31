const std = @import("std");

const device_module = @import("../../device.zig");
const pulse = @import("pulse.zig");
const stream_module = @import("../../stream.zig");
const sync = @import("sync.zig");
const sys = @import("sys.zig");
const tag = @import("tag.zig");

const assert = std.debug.assert;

const Direction = device_module.Direction;
const Stream = stream_module.Stream;

connection: pulse.Connection,
mutex: sync.Mutex,
slots: [stream_module.count_max]Slot,

const Streams = @This();

pub const Error = pulse.Error || error{StreamsExhausted};

pub const Slot = struct {
    active: bool,
    channel: u32,
    channels: u8,
    direction: Direction,
    killed: bool,
    overflows: u32,
    requested_bytes: u32,
    ring: Ring,
    underflows: u32,

    pub fn clear(slot: *Slot) void {
        slot.active = false;
        slot.channel = pulse.index_invalid;
        slot.channels = 1;
        slot.direction = .capture;
        slot.killed = false;
        slot.overflows = 0;
        slot.requested_bytes = 0;
        slot.ring.count = 0;
        slot.ring.head = 0;
        slot.underflows = 0;

        assert(!slot.active);
        assert(slot.ring.count == 0);
    }

    pub fn frame_bytes(slot: *const Slot) u32 {
        assert(slot.channels > 0);
        assert(slot.channels <= stream_module.channels_max);

        const result = @as(u32, slot.channels) * stream_module.sample_bytes;

        assert(result >= stream_module.sample_bytes);

        return result;
    }
};

pub const Ring = struct {
    count: u32,
    head: u32,
    samples: [stream_module.ring_samples]f32,

    pub fn push_bytes(ring: *Ring, bytes: []const u8) u32 {
        assert(bytes.len % stream_module.sample_bytes == 0);
        assert(ring.count <= stream_module.ring_samples);

        const offered: u32 = @intCast(bytes.len / stream_module.sample_bytes);
        const accepted = @min(offered, stream_module.ring_samples - ring.count);
        const tail = (ring.head + ring.count) % stream_module.ring_samples;
        const before_wrap = @min(accepted, stream_module.ring_samples - tail);
        const storage = std.mem.sliceAsBytes(ring.samples[0..]);
        const chunk_bytes = before_wrap * stream_module.sample_bytes;
        const wrapped_bytes = (accepted - before_wrap) * stream_module.sample_bytes;
        const target = storage[tail * stream_module.sample_bytes ..][0..chunk_bytes];

        @memcpy(target, bytes[0..chunk_bytes]);
        @memcpy(storage[0..wrapped_bytes], bytes[chunk_bytes..][0..wrapped_bytes]);

        ring.count += accepted;

        assert(ring.count <= stream_module.ring_samples);
        assert(accepted <= offered);

        return accepted;
    }

    pub fn pop(ring: *Ring, out: []f32) u32 {
        assert(out.len <= std.math.maxInt(u32));
        assert(ring.count <= stream_module.ring_samples);
        assert(ring.head < stream_module.ring_samples);

        const taken: u32 = @intCast(@min(out.len, ring.count));
        const before_wrap = @min(taken, stream_module.ring_samples - ring.head);

        @memcpy(out[0..before_wrap], ring.samples[ring.head..][0..before_wrap]);
        @memcpy(out[before_wrap..taken], ring.samples[0 .. taken - before_wrap]);

        ring.head = (ring.head + taken) % stream_module.ring_samples;
        ring.count -= taken;

        assert(taken <= out.len);

        return taken;
    }
};

pub const Request = struct {
    bytes: u32,
    channel: u32,
};

pub const Target = struct {
    channel: u32,
    direction: Direction,
};

pub const Notice = union(enum) {
    ignored,
    killed: Target,
    overflow: u32,
    request: Request,
    underflow: u32,
};

pub const Created = struct {
    channel: u32,
    device: []const u8,
    requested_bytes: u32,
};

pub const client_name = "mantra-streams";
pub const maxlength_default: u32 = 0xffffffff;
pub const pump_frames_max: u32 = 256;
pub const reply_frames_max: u32 = 4096;
pub const sample_format_float32le: u8 = 5;
pub const version_min: u32 = 13;
const media_name = "media.name";
const positions_mono = [_]u8{0};
const positions_stereo = [_]u8{ 1, 2 };

comptime {
    assert(std.mem.nativeToLittle(u32, 1) == 1);
    assert(stream_module.count_max <= std.math.maxInt(u8));
    assert(pump_frames_max > 0);
    assert(reply_frames_max >= pump_frames_max);
    assert(positions_stereo.len == stream_module.channels_max);
}

pub fn init(streams: *Streams) void {
    streams.connection.init();
    streams.mutex = .{};

    for (&streams.slots) |*slot| {
        slot.clear();
    }

    assert(!streams.connection.is_open());
    assert(streams.active_count() == 0);
}

pub fn deinit(streams: *Streams) void {
    streams.mutex.lock();
    defer streams.mutex.unlock();

    streams.connection.close();

    for (&streams.slots) |*slot| {
        slot.clear();
    }

    assert(!streams.connection.is_open());
}

pub fn open(streams: *Streams, options: *const Stream.Options) Error!Stream.Handle {
    assert(options.is_valid());

    streams.mutex.lock();
    defer streams.mutex.unlock();

    const index = streams.slot_free() orelse return error.StreamsExhausted;

    if (!streams.connection.is_open()) try streams.connection.open(client_name);
    errdefer streams.close_when_idle();

    if (streams.connection.version < version_min) return Error.Protocol;

    var writer = tag.Writer.init(&streams.connection.payload);

    creation_encode(&writer, options, streams.connection.version);

    const body = writer.written() catch return Error.Overflow;
    const serial = try streams.connection.send_command(creation_command(options.direction), body);
    const reply = try streams.await_reply(serial);

    const created = created_parse(reply, options, streams.connection.version) catch {
        return Error.Protocol;
    };

    if (!device_matches(options, created.device)) {
        try streams.delete(.{ .channel = created.channel, .direction = options.direction });

        return Error.Refused;
    }

    const slot = &streams.slots[index];

    slot.clear();
    slot.active = true;
    slot.channel = created.channel;
    slot.channels = options.channels;
    slot.direction = options.direction;
    slot.requested_bytes = created.requested_bytes;

    assert(slot.active);

    return @fromBackingInt(@as(u8, @intCast(index)));
}

pub fn close(streams: *Streams, handle: Stream.Handle) Error!void {
    assert(@backingInt(handle) < stream_module.count_max);

    streams.mutex.lock();
    defer streams.mutex.unlock();

    const slot = streams.slot_of(handle);

    defer streams.close_when_idle();
    defer slot.clear();

    if (slot.killed) return;
    if (!streams.connection.is_open()) return;

    try streams.delete(.{ .channel = slot.channel, .direction = slot.direction });
}

fn delete(streams: *Streams, target: Target) Error!void {
    assert(streams.connection.is_open());
    assert(target.channel != pulse.index_invalid);

    var writer = tag.Writer.init(&streams.connection.payload);

    writer.put_u32(target.channel);

    const body = writer.written() catch return Error.Overflow;

    const command: pulse.Command = switch (target.direction) {
        .capture => .delete_record_stream,
        .render => .delete_playback_stream,
    };

    const serial = try streams.connection.send_command(command, body);

    _ = streams.await_reply(serial) catch |err| switch (err) {
        Error.Refused => return,
        else => return err,
    };
}

fn device_matches(options: *const Stream.Options, device: []const u8) bool {
    assert(options.is_valid());
    assert(device.len <= pulse.packet_bytes_max);

    if (options.device.len == 0) return true;

    return std.mem.eql(u8, options.device, device);
}

pub fn pump(streams: *Streams) Error!void {
    streams.mutex.lock();
    defer streams.mutex.unlock();

    const handle = streams.connection.socket orelse return;
    var frames: u32 = 0;

    while (frames < pump_frames_max) : (frames += 1) {
        const ready = sys.readable(handle, 0) catch return Error.Transport;

        if (!ready) return;

        const frame = try streams.connection.receive_frame();

        frame_apply(&streams.slots, frame) catch return Error.Protocol;
    }

    assert(frames == pump_frames_max);
}

pub fn read(streams: *Streams, handle: Stream.Handle, out: []f32) u32 {
    assert(@backingInt(handle) < stream_module.count_max);
    assert(out.len <= std.math.maxInt(u32));

    streams.mutex.lock();
    defer streams.mutex.unlock();

    const slot = streams.slot_of(handle);

    assert(slot.direction == .capture);

    const whole = out.len - out.len % slot.channels;
    const result = slot.ring.pop(out[0..whole]);

    assert(result % slot.channels == 0);

    return result;
}

pub fn write(streams: *Streams, handle: Stream.Handle, samples: []const f32) Error!u32 {
    assert(@backingInt(handle) < stream_module.count_max);
    assert(samples.len <= std.math.maxInt(u32));

    streams.mutex.lock();
    defer streams.mutex.unlock();

    const slot = streams.slot_of(handle);

    assert(slot.direction == .render);
    assert(samples.len % slot.channels == 0);

    if (slot.killed) return 0;

    const frames_offered: u32 = @intCast(samples.len / slot.channels);
    const frames = @min(frames_offered, slot.requested_bytes / slot.frame_bytes());
    const count = frames * slot.channels;
    const bytes = std.mem.sliceAsBytes(samples[0..count]);
    const chunk = pulse.packet_bytes_max - pulse.packet_bytes_max % slot.frame_bytes();
    const chunk_count = (bytes.len + chunk - 1) / chunk;
    var chunk_index: usize = 0;

    while (chunk_index < chunk_count) : (chunk_index += 1) {
        const start = chunk_index * chunk;
        const length = @min(chunk, bytes.len - start);

        try streams.connection.send_memblock(slot.channel, bytes[start..][0..length]);
    }

    slot.requested_bytes -= @intCast(bytes.len);

    assert(count <= samples.len);

    return count;
}

pub fn status(streams: *Streams, handle: Stream.Handle) Stream.Status {
    assert(@backingInt(handle) < stream_module.count_max);

    streams.mutex.lock();
    defer streams.mutex.unlock();

    const slot = streams.slot_of(handle);
    const requested_frames = slot.requested_bytes / slot.frame_bytes();

    const result: Stream.Status = .{
        .available = slot.ring.count,
        .killed = slot.killed,
        .overflows = slot.overflows,
        .requested = requested_frames * slot.channels,
        .underflows = slot.underflows,
    };

    assert(result.available <= stream_module.ring_samples);

    return result;
}

pub fn descriptor(streams: *Streams) ?sys.Fd {
    streams.mutex.lock();
    defer streams.mutex.unlock();

    const result = streams.connection.socket;

    if (result) |handle| assert(handle >= 0);

    return result;
}

fn slot_free(streams: *const Streams) ?u32 {
    assert(streams.slots.len == stream_module.count_max);

    for (streams.slots, 0..) |slot, index| {
        if (slot.active) continue;

        const result: u32 = @intCast(index);

        assert(result < stream_module.count_max);

        return result;
    }

    return null;
}

fn slot_of(streams: *Streams, handle: Stream.Handle) *Slot {
    assert(@backingInt(handle) < stream_module.count_max);
    assert(streams.slots[@backingInt(handle)].active);

    return &streams.slots[@backingInt(handle)];
}

fn active_count(streams: *const Streams) u32 {
    var count: u32 = 0;

    for (streams.slots) |slot| {
        if (slot.active) count += 1;
    }

    assert(count <= stream_module.count_max);

    return count;
}

fn close_when_idle(streams: *Streams) void {
    assert(streams.active_count() <= stream_module.count_max);

    if (streams.active_count() > 0) return;

    streams.connection.close();
}

fn await_reply(streams: *Streams, serial: u32) Error![]const u8 {
    assert(streams.connection.is_open());

    var frames: u32 = 0;

    while (frames < reply_frames_max) : (frames += 1) {
        const frame = try streams.connection.receive_frame();

        if (frame.channel != pulse.channel_packet) {
            frame_apply(&streams.slots, frame) catch return Error.Protocol;

            continue;
        }

        var reader = tag.Reader.init(frame.body);
        const command = reader.read_u32() catch return Error.Protocol;
        const received = reader.read_u32() catch return Error.Protocol;

        if (received != serial) {
            frame_apply(&streams.slots, frame) catch return Error.Protocol;

            continue;
        }

        if (command == @backingInt(pulse.Command.err)) return Error.Refused;
        if (command != @backingInt(pulse.Command.reply)) return Error.Protocol;

        return frame.body[reader.offset..];
    }

    return Error.Protocol;
}

fn creation_command(direction: Direction) pulse.Command {
    const result: pulse.Command = switch (direction) {
        .capture => .create_record_stream,
        .render => .create_playback_stream,
    };

    return result;
}

pub fn creation_encode(writer: *tag.Writer, options: *const Stream.Options, version: u32) void {
    assert(options.is_valid());
    assert(version >= version_min);

    const positions: []const u8 = if (options.channels == 1) &positions_mono else &positions_stereo;
    const device: ?[]const u8 = if (options.device.len > 0) options.device else null;

    writer.put_sample_spec(.{
        .channels = options.channels,
        .format = sample_format_float32le,
        .rate = stream_module.sample_rate,
    });

    writer.put_channel_map(positions);
    writer.put_u32(pulse.index_invalid);
    writer.put_string(device);
    writer.put_u32(maxlength_default);
    writer.put_boolean(false);

    switch (options.direction) {
        .capture => record_encode(writer, options, version),
        .render => playback_encode(writer, options, version),
    }
}

fn playback_encode(writer: *tag.Writer, options: *const Stream.Options, version: u32) void {
    assert(options.direction == .render);
    assert(version >= version_min);

    const fragment_bytes = stream_module.fragment_frames * options.frame_bytes();
    const properties = [_]tag.Property{.{ .key = media_name, .value = options.name }};

    writer.put_u32(2 * fragment_bytes);
    writer.put_u32(fragment_bytes);
    writer.put_u32(fragment_bytes);
    writer.put_u32(0);
    writer.put_cvolume(options.channels, pulse.volume_norm);
    flags_encode(writer);
    writer.put_boolean(false);
    writer.put_boolean(true);
    writer.put_proplist(&properties);

    if (version >= 14) {
        writer.put_boolean(false);
        writer.put_boolean(false);
    }

    if (version >= 15) {
        writer.put_boolean(false);
        writer.put_boolean(false);
        writer.put_boolean(false);
    }

    if (version >= 17) writer.put_boolean(false);
    if (version >= 18) writer.put_boolean(false);
    if (version >= 21) writer.put_u8(0);
}

fn record_encode(writer: *tag.Writer, options: *const Stream.Options, version: u32) void {
    assert(options.direction == .capture);
    assert(version >= version_min);

    const fragment_bytes = stream_module.fragment_frames * options.frame_bytes();
    const properties = [_]tag.Property{.{ .key = media_name, .value = options.name }};

    writer.put_u32(fragment_bytes);
    flags_encode(writer);
    writer.put_boolean(false);
    writer.put_boolean(true);
    writer.put_proplist(&properties);
    writer.put_u32(pulse.index_invalid);

    if (version >= 14) writer.put_boolean(false);

    if (version >= 15) {
        writer.put_boolean(false);
        writer.put_boolean(false);
    }

    if (version >= 22) {
        writer.put_u8(0);
        writer.put_cvolume(options.channels, pulse.volume_norm);
        writer.put_boolean(false);
        writer.put_boolean(false);
        writer.put_boolean(false);
        writer.put_boolean(false);
        writer.put_boolean(false);
    }
}

fn flags_encode(writer: *tag.Writer) void {
    const flag_count: u32 = 7;

    assert(writer.buffer.len > flag_count);

    var index: u32 = 0;

    while (index < flag_count) : (index += 1) {
        writer.put_boolean(false);
    }

    assert(index == flag_count);
}

pub fn created_parse(
    reply: []const u8,
    options: *const Stream.Options,
    version: u32,
) tag.Error!Created {
    assert(reply.len <= pulse.packet_bytes_max);
    assert(options.is_valid());
    assert(version >= version_min);

    var reader = tag.Reader.init(reply);
    const channel = try reader.read_u32();
    const stream_index = try reader.read_u32();

    if (channel == pulse.index_invalid) return tag.Error.Unexpected;
    if (stream_index == pulse.index_invalid) return tag.Error.Unexpected;

    const requested_bytes = if (options.direction == .render) try reader.read_u32() else 0;
    const attributes: u32 = if (options.direction == .render) 4 else 2;
    var attribute: u32 = 0;

    while (attribute < attributes) : (attribute += 1) {
        _ = try reader.read_u32();
    }

    const spec = try reader.read_sample_spec();

    if (spec.format != sample_format_float32le) return tag.Error.Unexpected;
    if (spec.channels != options.channels) return tag.Error.Unexpected;
    if (spec.rate != stream_module.sample_rate) return tag.Error.Unexpected;

    try reader.skip();

    _ = try reader.read_u32();

    const device = try reader.read_string() orelse return tag.Error.Unexpected;

    return .{ .channel = channel, .device = device, .requested_bytes = requested_bytes };
}

pub fn frame_apply(slots: []Slot, frame: pulse.Frame) tag.Error!void {
    assert(slots.len == stream_module.count_max);
    assert(frame.body.len <= pulse.packet_bytes_max);

    if (frame.channel != pulse.channel_packet) return memblock_apply(slots, frame);

    const notice = try notice_parse(frame.body);

    if (notice == .ignored) return;

    notice_apply(slots, notice);
}

pub fn notice_parse(body: []const u8) tag.Error!Notice {
    assert(body.len <= pulse.packet_bytes_max);

    var reader = tag.Reader.init(body);
    const command = try reader.read_u32();

    _ = try reader.read_u32();

    const known = std.enums.fromInt(pulse.Command, command) orelse return .ignored;

    const result: Notice = switch (known) {
        .request => .{ .request = .{
            .channel = try reader.read_u32(),
            .bytes = try reader.read_u32(),
        } },
        .overflow => .{ .overflow = try reader.read_u32() },
        .underflow => .{ .underflow = try reader.read_u32() },
        .playback_stream_killed => .{ .killed = .{
            .channel = try reader.read_u32(),
            .direction = .render,
        } },
        .record_stream_killed => .{ .killed = .{
            .channel = try reader.read_u32(),
            .direction = .capture,
        } },
        else => .ignored,
    };

    return result;
}

fn notice_apply(slots: []Slot, notice: Notice) void {
    assert(slots.len == stream_module.count_max);
    assert(notice != .ignored);

    for (slots) |*slot| {
        switch (notice) {
            .ignored => unreachable,
            .killed => |target| {
                if (slot_matches(slot, target)) slot.killed = true;
            },
            .overflow => |channel| {
                const target: Target = .{ .channel = channel, .direction = .render };

                if (slot_matches(slot, target)) slot.overflows +|= 1;
            },
            .request => |request| {
                const target: Target = .{ .channel = request.channel, .direction = .render };

                if (slot_matches(slot, target)) slot.requested_bytes +|= request.bytes;
            },
            .underflow => |channel| {
                const target: Target = .{ .channel = channel, .direction = .render };

                if (slot_matches(slot, target)) slot.underflows +|= 1;
            },
        }
    }
}

fn slot_matches(slot: *const Slot, target: Target) bool {
    assert(slot.channels > 0);
    assert(target.direction.is_valid());

    if (!slot.active) return false;
    if (slot.direction != target.direction) return false;

    return slot.channel == target.channel;
}

fn memblock_apply(slots: []Slot, frame: pulse.Frame) tag.Error!void {
    assert(frame.channel != pulse.channel_packet);
    assert(slots.len == stream_module.count_max);

    const target: Target = .{ .channel = frame.channel, .direction = .capture };

    for (slots) |*slot| {
        if (!slot_matches(slot, target)) continue;
        if (frame.body.len % slot.frame_bytes() != 0) return tag.Error.Unexpected;

        const offered: u32 = @intCast(frame.body.len / stream_module.sample_bytes);
        const accepted = slot.ring.push_bytes(frame.body);

        if (accepted < offered) slot.overflows +|= 1;

        return;
    }
}

const testing = std.testing;

const SlotTable = struct {
    slots: [stream_module.count_max]Slot,

    fn init(table: *SlotTable) void {
        for (&table.slots) |*slot| {
            slot.clear();
        }

        assert(!table.slots[0].active);
    }
};

fn capture_options(channels: u8) Stream.Options {
    assert(channels > 0);

    return .{
        .channels = channels,
        .device = "mantra.monitor",
        .direction = .capture,
        .name = "Probe",
    };
}

fn render_options(channels: u8) Stream.Options {
    assert(channels > 0);

    return .{ .channels = channels, .device = "mantra", .direction = .render, .name = "Probe" };
}

fn notice_bytes(storage: []u8, values: []const u32) ![]const u8 {
    assert(values.len >= 2);
    assert(storage.len >= values.len * 5);

    var writer = tag.Writer.init(storage);

    for (values) |value| {
        writer.put_u32(value);
    }

    return writer.written();
}

test "a mono record stream request matches the protocol layout at version 32" {
    var storage: [512]u8 = undefined;
    var writer = tag.Writer.init(&storage);
    const options = capture_options(1);

    creation_encode(&writer, &options, 32);

    const bytes = try writer.written();

    const head = [_]u8{
        'a',  5,   1,   0x00, 0x00, 0xbb, 0x80,
        'm',  1,   0,   'L',  0xff, 0xff, 0xff,
        0xff, 't', 'm', 'a',  'n',  't',  'r',
        'a',  '.', 'm', 'o',  'n',  'i',  't',
        'o',  'r', 0,   'L',  0xff, 0xff, 0xff,
        0xff, '0', 'L', 0x00, 0x00, 0x07, 0x80,
        '0',  '0', '0', '0',  '0',  '0',  '0',
        '0',  '1', 'P',
    };

    try testing.expectEqualSlices(u8, &head, bytes[0..head.len]);

    var reader = tag.Reader.init(bytes[head.len - 1 ..]);

    try reader.skip();
    try testing.expectEqual(pulse.index_invalid, try reader.read_u32());
    try testing.expect(!try reader.read_boolean());
    try testing.expect(!try reader.read_boolean());
    try testing.expect(!try reader.read_boolean());
    try testing.expectEqual(@as(u8, 0), try reader.read_u8());

    const volume = try reader.read_cvolume();

    try testing.expectEqual(@as(u8, 1), volume.channels);
    try testing.expectEqual(pulse.volume_norm, volume.level);

    var flags: u32 = 0;

    while (flags < 5) : (flags += 1) {
        try testing.expect(!try reader.read_boolean());
    }

    try testing.expect(reader.is_empty());
}

test "a stereo playback stream request carries the buffer attributes in bytes" {
    var storage: [512]u8 = undefined;
    var writer = tag.Writer.init(&storage);
    const options = render_options(2);

    creation_encode(&writer, &options, 32);

    var reader = tag.Reader.init(try writer.written());
    const spec = try reader.read_sample_spec();

    try testing.expectEqual(@as(u8, 2), spec.channels);

    try reader.skip();

    try testing.expectEqual(pulse.index_invalid, try reader.read_u32());
    try testing.expectEqualStrings("mantra", (try reader.read_string()).?);
    try testing.expectEqual(maxlength_default, try reader.read_u32());
    try testing.expect(!try reader.read_boolean());
    try testing.expectEqual(@as(u32, 2 * 480 * 8), try reader.read_u32());
    try testing.expectEqual(@as(u32, 480 * 8), try reader.read_u32());
    try testing.expectEqual(@as(u32, 480 * 8), try reader.read_u32());
    try testing.expectEqual(@as(u32, 0), try reader.read_u32());
    try testing.expectEqual(@as(u8, 2), (try reader.read_cvolume()).channels);

    var booleans: u32 = 0;

    while (booleans < 7 + 2) : (booleans += 1) {
        _ = try reader.read_boolean();
    }

    try reader.skip();

    booleans = 0;

    while (booleans < 2 + 3 + 1 + 1) : (booleans += 1) {
        try testing.expect(!try reader.read_boolean());
    }

    try testing.expectEqual(@as(u8, 0), try reader.read_u8());
    try testing.expect(reader.is_empty());
}

test "an empty device name asks the server for its default" {
    var storage: [512]u8 = undefined;
    var writer = tag.Writer.init(&storage);
    var options = capture_options(2);

    options.device = "";

    creation_encode(&writer, &options, 13);

    var reader = tag.Reader.init(try writer.written());

    _ = try reader.read_sample_spec();

    try reader.skip();

    _ = try reader.read_u32();

    try testing.expect(try reader.read_string() == null);
}

test "a playback reply yields the channel and the first request" {
    var storage: [256]u8 = undefined;
    var writer = tag.Writer.init(&storage);
    const options = render_options(2);

    writer.put_u32(3);
    writer.put_u32(41);
    writer.put_u32(7680);
    writer.put_u32(maxlength_default);
    writer.put_u32(7680);
    writer.put_u32(3840);
    writer.put_u32(3840);
    writer.put_sample_spec(.{ .channels = 2, .format = sample_format_float32le, .rate = 48000 });

    writer.put_channel_map(&positions_stereo);
    writer.put_u32(12);
    writer.put_string("mantra");
    writer.put_boolean(false);

    const created = try created_parse(try writer.written(), &options, 32);

    try testing.expectEqual(@as(u32, 3), created.channel);
    try testing.expectEqual(@as(u32, 7680), created.requested_bytes);
    try testing.expectEqualStrings("mantra", created.device);
    try testing.expect(device_matches(&options, created.device));
    try testing.expect(!device_matches(&options, "alsa_output.default"));
}

test "a reply with another sample format is refused" {
    var storage: [256]u8 = undefined;
    var writer = tag.Writer.init(&storage);
    const options = capture_options(1);

    writer.put_u32(0);
    writer.put_u32(9);
    writer.put_u32(maxlength_default);
    writer.put_u32(1920);
    writer.put_sample_spec(.{ .channels = 1, .format = 3, .rate = 48000 });

    try testing.expectError(
        tag.Error.Unexpected,
        created_parse(try writer.written(), &options, 32),
    );
}

test "a request notice adds credit to the playback stream on its channel" {
    var table: SlotTable = undefined;
    var storage: [64]u8 = undefined;

    table.init();
    table.slots[1].active = true;
    table.slots[1].channel = 4;
    table.slots[1].direction = .render;

    const command = @backingInt(pulse.Command.request);
    const body = try notice_bytes(&storage, &.{ command, pulse.index_invalid, 4, 3840 });

    try frame_apply(&table.slots, .{ .body = body, .channel = pulse.channel_packet });
    try frame_apply(&table.slots, .{ .body = body, .channel = pulse.channel_packet });

    try testing.expectEqual(@as(u32, 7680), table.slots[1].requested_bytes);
    try testing.expectEqual(@as(u32, 0), table.slots[0].requested_bytes);
}

test "underflow, overflow, and kill notices land on their own stream" {
    var table: SlotTable = undefined;
    var storage: [64]u8 = undefined;

    table.init();
    table.slots[0].active = true;
    table.slots[0].channel = 2;
    table.slots[0].direction = .render;

    const underflow = @backingInt(pulse.Command.underflow);
    const overflow = @backingInt(pulse.Command.overflow);
    const killed = @backingInt(pulse.Command.playback_stream_killed);
    const tags = [_]u32{ underflow, overflow, killed };

    for (tags) |command| {
        const body = try notice_bytes(&storage, &.{ command, pulse.index_invalid, 2 });

        try frame_apply(&table.slots, .{ .body = body, .channel = pulse.channel_packet });
    }

    try testing.expectEqual(@as(u32, 1), table.slots[0].underflows);
    try testing.expectEqual(@as(u32, 1), table.slots[0].overflows);
    try testing.expect(table.slots[0].killed);
}

test "record data lands in the ring of the stream on its channel" {
    var table: SlotTable = undefined;

    table.init();
    table.slots[2].active = true;
    table.slots[2].channel = 6;
    table.slots[2].channels = 2;

    const values = [_]f32{ 0.25, -0.5, 1.0, 0.0 };

    try frame_apply(&table.slots, .{ .body = std.mem.sliceAsBytes(&values), .channel = 6 });

    var out: [8]f32 = undefined;
    const count = table.slots[2].ring.pop(&out);

    try testing.expectEqual(@as(u32, 4), count);
    try testing.expectEqualSlices(f32, &values, out[0..4]);
}

test "record data that splits a frame is a protocol error" {
    var table: SlotTable = undefined;

    table.init();
    table.slots[0].active = true;
    table.slots[0].channel = 1;
    table.slots[0].channels = 2;

    const values = [_]f32{ 0.25, -0.5, 1.0 };
    const frame: pulse.Frame = .{ .body = std.mem.sliceAsBytes(&values), .channel = 1 };

    try testing.expectError(tag.Error.Unexpected, frame_apply(&table.slots, frame));
}

test "a full ring keeps the oldest samples and counts the overflow" {
    var table: SlotTable = undefined;

    table.init();
    table.slots[0].active = true;
    table.slots[0].channel = 0;

    const chunk: [stream_module.ring_samples / 2 + 8]f32 = @splat(0.5);
    const bytes = std.mem.sliceAsBytes(&chunk);

    try frame_apply(&table.slots, .{ .body = bytes, .channel = 0 });
    try frame_apply(&table.slots, .{ .body = bytes, .channel = 0 });

    try testing.expectEqual(stream_module.ring_samples, table.slots[0].ring.count);
    try testing.expectEqual(@as(u32, 1), table.slots[0].overflows);
}

test "the ring returns samples in order across the wrap" {
    var ring: Ring = undefined;

    ring.count = 0;
    ring.head = stream_module.ring_samples - 3;

    const values = [_]f32{ 1, 2, 3, 4, 5, 6 };
    const accepted = ring.push_bytes(std.mem.sliceAsBytes(&values));

    try testing.expectEqual(@as(u32, 6), accepted);

    var out: [6]f32 = undefined;
    const taken = ring.pop(&out);

    try testing.expectEqual(@as(u32, 6), taken);
    try testing.expectEqualSlices(f32, &values, &out);
    try testing.expectEqual(@as(u32, 3), ring.head);
}

test "a notice with an unknown command is ignored" {
    var storage: [64]u8 = undefined;
    const body = try notice_bytes(&storage, &.{ 999, pulse.index_invalid, 5 });

    try testing.expectEqual(Notice.ignored, try notice_parse(body));
}

test "a frame with an unknown command leaves an active stream unchanged" {
    var table: SlotTable = undefined;
    var storage: [64]u8 = undefined;

    table.init();
    table.slots[1].active = true;
    table.slots[1].channel = 4;
    table.slots[1].direction = .render;

    const body = try notice_bytes(&storage, &.{ 999, pulse.index_invalid, 4, 3840 });

    try frame_apply(&table.slots, .{ .body = body, .channel = pulse.channel_packet });

    try testing.expect(!table.slots[1].killed);
    try testing.expectEqual(@as(u32, 0), table.slots[1].overflows);
    try testing.expectEqual(@as(u32, 0), table.slots[1].requested_bytes);
    try testing.expectEqual(@as(u32, 0), table.slots[1].underflows);
}
