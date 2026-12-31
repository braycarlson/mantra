const std = @import("std");

const fuzz = @import("../../testing/fuzz.zig");
const pulse = @import("pulse.zig");
const stream_module = @import("../../stream.zig");
const Streams = @import("streams.zig");
const tag = @import("tag.zig");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Stream = stream_module.Stream;

const Table = struct {
    before: [stream_module.count_max]Snapshot,
    slots: [stream_module.count_max]Streams.Slot,
    storage: [body_bytes_max]u8,
};

const Snapshot = struct {
    active: bool,
    channel: u32,
    killed: bool,
    overflows: u32,
    requested_bytes: u32,
    ring_count: u32,
    underflows: u32,
};

const Kind = enum {
    memblock,
    noise,
    notice,
    reply,
};

const body_bytes_max: u32 = 4096;
const channels_max: u32 = stream_module.count_max + 2;
const commands = [_]pulse.Command{
    .request,
    .overflow,
    .underflow,
    .playback_stream_killed,
    .record_stream_killed,
    .started,
    .reply,
    .err,
    .subscribe_event,
};

comptime {
    assert(body_bytes_max % stream_module.sample_bytes == 0);
    assert(channels_max > stream_module.count_max);
}

pub fn main(gpa: Allocator, args: fuzz.Arguments) !void {
    assert(args.events_max >= 1);

    const table = try gpa.create(Table);
    defer gpa.destroy(table);

    var prng = std.Random.DefaultPrng.init(args.seed);
    const random = prng.random();
    var event: u32 = 0;

    slots_randomize(random, table);

    while (event < args.events_max) : (event += 1) {
        if (random.uintLessThan(u32, 64) == 0) slots_randomize(random, table);

        try fuzz_event(random, table);
    }

    assert(event == args.events_max);
}

fn slots_randomize(random: std.Random, table: *Table) void {
    assert(table.slots.len == stream_module.count_max);

    for (&table.slots) |*slot| {
        slot.clear();

        if (random.boolean()) continue;

        slot.active = true;
        slot.channel = random.uintLessThan(u32, channels_max);
        slot.channels = random.intRangeAtMost(u8, 1, stream_module.channels_max);
        slot.direction = if (random.boolean()) .capture else .render;
        slot.requested_bytes = random.int(u32);
    }
}

fn fuzz_event(random: std.Random, table: *Table) !void {
    assert(table.slots.len == stream_module.count_max);

    snapshot_take(table);

    const frame = frame_build(random, table);
    const result = Streams.frame_apply(&table.slots, frame);

    if (result) |_| {} else |err| switch (err) {
        tag.Error.Overflow, tag.Error.Truncated, tag.Error.Unexpected => {},
    }

    try invariants_check(table);
    try reply_check(random, table);
}

fn frame_build(random: std.Random, table: *Table) pulse.Frame {
    assert(table.storage.len == body_bytes_max);

    const result: pulse.Frame = switch (random.enumValue(Kind)) {
        .memblock => .{
            .body = memblock_build(random, &table.storage),
            .channel = random.uintLessThan(u32, channels_max),
        },
        .noise => .{
            .body = noise_build(random, &table.storage),
            .channel = if (random.boolean()) pulse.channel_packet else random.int(u32),
        },
        .notice => .{
            .body = notice_build(random, &table.storage),
            .channel = pulse.channel_packet,
        },
        .reply => .{ .body = noise_build(random, &table.storage), .channel = pulse.channel_packet },
    };

    return result;
}

fn memblock_build(random: std.Random, storage: *[body_bytes_max]u8) []const u8 {
    assert(storage.len % stream_module.sample_bytes == 0);

    const samples = random.uintAtMost(u32, body_bytes_max / stream_module.sample_bytes);
    const bytes = samples * stream_module.sample_bytes;
    var trim: u32 = 0;

    if (bytes > 0) {
        if (random.uintLessThan(u32, 8) == 0) trim = random.uintAtMost(u32, 3);
    }

    const result = storage[0 .. bytes - trim];

    random.bytes(result);

    assert(result.len <= body_bytes_max);

    return result;
}

fn noise_build(random: std.Random, storage: *[body_bytes_max]u8) []const u8 {
    assert(storage.len == body_bytes_max);

    const length = random.uintAtMost(u32, 64);
    const result = storage[0..length];

    random.bytes(result);

    return result;
}

fn notice_build(random: std.Random, storage: *[body_bytes_max]u8) []const u8 {
    assert(storage.len == body_bytes_max);

    var writer = tag.Writer.init(storage);
    const command = commands[random.uintLessThan(usize, commands.len)];
    const values = random.uintAtMost(u32, 3);
    var index: u32 = 0;

    writer.put_u32(@backingInt(command));
    writer.put_u32(random.int(u32));

    while (index < values) : (index += 1) {
        const known = random.uintLessThan(u32, channels_max);
        const value = if (random.boolean()) known else random.int(u32);

        writer.put_u32(value);
    }

    const result = writer.written() catch @panic("the writer buffer holds every generated message");

    if (result.len == 0) return result;
    if (random.uintLessThan(u32, 4) != 0) return result;

    return result[0..random.uintLessThan(usize, result.len)];
}

fn snapshot_take(table: *Table) void {
    assert(table.before.len == table.slots.len);

    for (&table.before, table.slots) |*snapshot, slot| {
        snapshot.* = .{
            .active = slot.active,
            .channel = slot.channel,
            .killed = slot.killed,
            .overflows = slot.overflows,
            .requested_bytes = slot.requested_bytes,
            .ring_count = slot.ring.count,
            .underflows = slot.underflows,
        };
    }
}

fn invariants_check(table: *const Table) !void {
    assert(table.before.len == table.slots.len);

    for (table.before, table.slots) |snapshot, slot| {
        try std.testing.expectEqual(snapshot.active, slot.active);
        try std.testing.expectEqual(snapshot.channel, slot.channel);
        try std.testing.expect(slot.ring.count <= stream_module.ring_samples);
        try std.testing.expect(slot.ring.head < stream_module.ring_samples);
        try std.testing.expect(slot.ring.count % slot.channels == 0 or slot.direction == .render);
        try std.testing.expect(slot.overflows >= snapshot.overflows);
        try std.testing.expect(slot.underflows >= snapshot.underflows);
        try std.testing.expect(slot.requested_bytes >= snapshot.requested_bytes);

        if (snapshot.killed) try std.testing.expect(slot.killed);

        if (!slot.active) {
            try std.testing.expectEqual(snapshot.ring_count, slot.ring.count);
            try std.testing.expectEqual(snapshot.requested_bytes, slot.requested_bytes);
            try std.testing.expectEqual(snapshot.killed, slot.killed);
        }

        if (slot.direction == .capture) {
            try std.testing.expectEqual(snapshot.requested_bytes, slot.requested_bytes);
        }
    }
}

fn reply_check(random: std.Random, table: *Table) !void {
    assert(table.storage.len == body_bytes_max);

    const options: Stream.Options = .{
        .channels = random.intRangeAtMost(u8, 1, stream_module.channels_max),
        .device = "probe",
        .direction = if (random.boolean()) .capture else .render,
        .name = "Probe",
    };

    const bytes = reply_build(random, &table.storage, &options);
    const version = random.intRangeAtMost(u32, Streams.version_min, pulse.protocol_version);

    const created = Streams.created_parse(bytes, &options, version) catch |err| switch (err) {
        tag.Error.Overflow, tag.Error.Truncated, tag.Error.Unexpected => return,
    };

    try std.testing.expect(created.channel != pulse.index_invalid);
    try std.testing.expect(created.device.len <= bytes.len);

    if (options.direction == .capture) {
        try std.testing.expectEqual(@as(u32, 0), created.requested_bytes);
    }
}

fn reply_build(
    random: std.Random,
    storage: *[body_bytes_max]u8,
    options: *const Stream.Options,
) []const u8 {
    assert(options.is_valid());

    var writer = tag.Writer.init(storage);
    const words: u32 = if (options.direction == .render) 7 else 4;
    var index: u32 = 0;

    while (index < words) : (index += 1) {
        const invalid = random.uintLessThan(u32, 16) == 0;

        writer.put_u32(if (invalid) pulse.index_invalid else random.int(u32));
    }

    writer.put_sample_spec(.{
        .channels = if (random.uintLessThan(u32, 8) == 0) 2 else options.channels,
        .format = if (random.uintLessThan(u32, 8) == 0) 3 else Streams.sample_format_float32le,
        .rate = if (random.uintLessThan(u32, 8) == 0) 44100 else stream_module.sample_rate,
    });

    writer.put_channel_map(&.{ 1, 2 });
    writer.put_u32(random.int(u32));
    writer.put_string(if (random.boolean()) "probe" else null);
    writer.put_boolean(random.boolean());

    const result = writer.written() catch @panic("the writer buffer holds every generated message");

    if (random.uintLessThan(u32, 4) != 0) return result;

    const scrambled = storage[0..result.len];
    const flips = random.intRangeAtMost(u32, 1, 4);
    var flip: u32 = 0;

    while (flip < flips) : (flip += 1) {
        scrambled[random.uintLessThan(usize, scrambled.len)] ^= @as(u8, 1) << random.int(u3);
    }

    return scrambled[0..random.uintAtMost(usize, scrambled.len)];
}

test "the streams fuzzer holds for the smoke seed" {
    const arguments: fuzz.Arguments = .{
        .events_max = fuzz.events_max_smoke,
        .seed = fuzz.seed_smoke,
    };

    try main(std.testing.allocator, arguments);
}
