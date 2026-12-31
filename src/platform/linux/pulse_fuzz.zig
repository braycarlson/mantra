const std = @import("std");

const device_module = @import("../../device.zig");
const fuzz = @import("../../testing/fuzz.zig");
const pulse = @import("pulse.zig");
const tag = @import("tag.zig");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const testing = std.testing;

const State = device_module.Device.State;

const Kind = enum {
    sink,
    sink_input,
    source,
    source_output,
};

const Expected = struct {
    channels: u8,
    corked: bool,
    description: ?[]const u8,
    device: u32,
    index: u32,
    level: u32,
    muted: bool,
    name: ?[]const u8,
    owner_module: u32,
    state: State,
};

const Encoder = struct {
    bytes: [encoded_bytes_max]u8,
    len: usize,
    text: [text_bytes_total_max]u8,
    text_len: usize,

    fn reset(encoder: *Encoder) void {
        encoder.len = 0;
        encoder.text_len = 0;

        assert(encoder.len == 0);
    }

    fn written(encoder: *const Encoder) []const u8 {
        assert(encoder.len <= encoded_bytes_max);

        return encoder.bytes[0..encoder.len];
    }

    fn put(encoder: *Encoder, chunk: []const u8) void {
        assert(encoder.len + chunk.len <= encoded_bytes_max);

        @memcpy(encoder.bytes[encoder.len..][0..chunk.len], chunk);

        encoder.len += chunk.len;
    }

    fn put_tagged(encoder: *Encoder, comptime T: type, prefix: u8, value: T) void {
        var chunk: [1 + @sizeOf(T)]u8 = undefined;

        chunk[0] = prefix;
        std.mem.writeInt(T, chunk[1..], value, .big);

        encoder.put(&chunk);
    }

    fn put_boolean(encoder: *Encoder, value: bool) void {
        encoder.put(if (value) "1" else "0");
    }

    fn put_string(encoder: *Encoder, value: ?[]const u8) void {
        if (value) |bytes| assert(bytes.len <= text_bytes_max);

        const text = value orelse {
            encoder.put("N");

            return;
        };

        assert(std.mem.findScalar(u8, text, 0) == null);

        encoder.put("t");
        encoder.put(text);
        encoder.put(&.{0});
    }

    fn put_sample_spec(encoder: *Encoder, random: std.Random) void {
        var chunk: [7]u8 = undefined;

        chunk[0] = 'a';
        chunk[1] = random.int(u8);
        chunk[2] = random.intRangeAtMost(u8, 1, tag.channels_max);
        std.mem.writeInt(u32, chunk[3..7], random.int(u32), .big);

        encoder.put(&chunk);
    }

    fn put_channel_map(encoder: *Encoder, random: std.Random) void {
        const count = random.intRangeAtMost(u8, 1, positions_max);

        encoder.put(&.{ 'm', count });

        for (0..count) |_| {
            encoder.put(&.{random.int(u8)});
        }
    }

    fn put_cvolume(encoder: *Encoder, random: std.Random, channels: u8) u32 {
        assert(channels > 0);
        assert(channels <= tag.channels_max);

        var highest: u32 = 0;

        encoder.put(&.{ 'v', channels });

        for (0..channels) |_| {
            const level = random.int(u32);
            var chunk: [4]u8 = undefined;

            std.mem.writeInt(u32, &chunk, level, .big);

            encoder.put(&chunk);
            highest = @max(highest, level);
        }

        return highest;
    }

    fn put_proplist(encoder: *Encoder, random: std.Random) void {
        const count = random.uintAtMost(u32, entries_max);

        encoder.put("P");

        for (0..count) |_| {
            const key = encoder.random_text(random, 1);
            const value = encoder.random_text(random, 0);
            const length: u32 = @intCast(value.len);

            encoder.put_string(key);
            encoder.put_tagged(u32, 'L', length);
            encoder.put_tagged(u32, 'x', length);
            encoder.put(value);
        }

        encoder.put("N");
    }

    fn put_format_info(encoder: *Encoder, random: std.Random) void {
        encoder.put(&.{ 'f', 'B', random.int(u8) });
        encoder.put_proplist(random);
    }

    fn random_string(encoder: *Encoder, random: std.Random) ?[]const u8 {
        if (random.uintLessThan(u32, string_null_odds) == 0) return null;
        return encoder.random_text(random, 0);
    }

    fn random_text(encoder: *Encoder, random: std.Random, length_min: u32) []const u8 {
        assert(length_min <= text_bytes_max);

        const length = random.intRangeAtMost(u32, length_min, text_bytes_max);

        assert(encoder.text_len + length <= text_bytes_total_max);

        const result = encoder.text[encoder.text_len..][0..length];

        random.bytes(result);

        for (result) |*byte| {
            if (byte.* == 0) byte.* = 1;
        }

        encoder.text_len += length;

        return result;
    }
};

const Scratch = struct {
    encoder: Encoder,
    expected: [records_max]Expected,
    list: pulse.DeviceList,
    noise: [encoded_bytes_max]u8,
};

const devices_attached_max: u32 = 16;
const encoded_bytes_max: usize = 32 * 1024;
const entries_max: u32 = 4;
const formats_listed_max: u8 = 3;
const noise_odds: u32 = 4;
const ports_listed_max: u32 = 4;
const positions_max: u8 = 8;
const records_max: u32 = 8;
const streams_attached_max: u32 = 64;
const string_null_odds: u32 = 8;
const text_bytes_max: u32 = 32;
const text_bytes_total_max: u32 = 16 * 1024;
const version_max: u32 = 40;

comptime {
    assert(ports_listed_max <= pulse.ports_max);
    assert(formats_listed_max <= pulse.formats_max);
    assert(devices_attached_max <= device_module.count_max);
    assert(streams_attached_max <= pulse.streams_max);
}

pub fn main(gpa: Allocator, args: fuzz.Arguments) !void {
    assert(args.events_max >= 1);

    const scratch = try gpa.create(Scratch);
    defer gpa.destroy(scratch);

    var prng = std.Random.DefaultPrng.init(args.seed);
    const random = prng.random();
    var event: u32 = 0;

    while (event < args.events_max) : (event += 1) {
        try fuzz_event(scratch, random);
        try check_attach(&scratch.list, random);
    }

    assert(event == args.events_max);
}

fn fuzz_event(scratch: *Scratch, random: std.Random) !void {
    const kind = random.enumValue(Kind);
    const version = random.uintAtMost(u32, version_max);
    const count = random.intRangeAtMost(u32, 1, records_max);
    const encoder = &scratch.encoder;

    encoder.reset();

    scratch.expected[0] = record_encode(encoder, random, kind, version);

    const record_end = encoder.len;

    for (scratch.expected[1..count]) |*expected| {
        expected.* = record_encode(encoder, random, kind, version);
    }

    const bytes = encoder.written();

    try check_records(bytes, kind, version, scratch.expected[0..count]);
    try check_truncated(random, bytes[0..record_end], kind, version);
    try check_noise(random, &scratch.noise, bytes, kind, version);
}

fn record_encode(encoder: *Encoder, random: std.Random, kind: Kind, version: u32) Expected {
    assert(version <= version_max);

    const result = switch (kind) {
        .sink, .source => device_encode(encoder, random, kind, version),
        .sink_input, .source_output => stream_encode(encoder, random, kind, version),
    };

    return result;
}

fn device_encode(encoder: *Encoder, random: std.Random, kind: Kind, version: u32) Expected {
    assert(kind == .sink or kind == .source);

    var result: Expected = undefined;

    result.corked = false;
    result.device = pulse.index_invalid;
    result.index = random.int(u32);
    result.name = encoder.random_string(random);
    result.description = encoder.random_string(random);
    result.channels = random.intRangeAtMost(u8, 1, tag.channels_max);
    result.muted = random.boolean();
    result.owner_module = random.int(u32);
    result.state = .unknown;

    encoder.put_tagged(u32, 'L', result.index);
    encoder.put_string(result.name);
    encoder.put_string(result.description);
    encoder.put_sample_spec(random);
    encoder.put_channel_map(random);
    encoder.put_tagged(u32, 'L', result.owner_module);
    result.level = encoder.put_cvolume(random, result.channels);
    encoder.put_boolean(result.muted);
    encoder.put_tagged(u32, 'L', random.int(u32));
    encoder.put_string(encoder.random_string(random));
    encoder.put_tagged(u64, 'U', random.int(u64));
    encoder.put_string(encoder.random_string(random));
    encoder.put_tagged(u32, 'L', random.int(u32));

    if (version >= 13) {
        encoder.put_proplist(random);
        encoder.put_tagged(u64, 'U', random.int(u64));
    }

    if (version >= 15) {
        const raw = random_state(random);

        encoder.put_tagged(u32, 'V', random.int(u32));
        encoder.put_tagged(u32, 'L', raw);
        encoder.put_tagged(u32, 'L', random.int(u32));
        encoder.put_tagged(u32, 'L', random.int(u32));
        result.state = state_expected(raw);
    }

    if (version >= 16) ports_encode(encoder, random, version);
    if (version >= formats_from(kind)) formats_encode(encoder, random);

    return result;
}

fn ports_encode(encoder: *Encoder, random: std.Random, version: u32) void {
    assert(version >= 16);

    const count = random.uintAtMost(u32, ports_listed_max);

    encoder.put_tagged(u32, 'L', count);

    for (0..count) |_| {
        encoder.put_string(encoder.random_string(random));
        encoder.put_string(encoder.random_string(random));
        encoder.put_tagged(u32, 'L', random.int(u32));

        if (version >= 24) encoder.put_tagged(u32, 'L', random.int(u32));

        if (version >= 34) {
            encoder.put_string(encoder.random_string(random));
            encoder.put_tagged(u32, 'L', random.int(u32));
        }
    }

    encoder.put_string(encoder.random_string(random));
}

fn formats_encode(encoder: *Encoder, random: std.Random) void {
    const count = random.intRangeAtMost(u8, 1, formats_listed_max);

    encoder.put(&.{ 'B', count });

    for (0..count) |_| {
        encoder.put_format_info(random);
    }
}

fn stream_encode(encoder: *Encoder, random: std.Random, kind: Kind, version: u32) Expected {
    assert(kind == .sink_input or kind == .source_output);

    var result: Expected = undefined;

    result.channels = 0;
    result.corked = false;
    result.description = null;
    result.device = random.int(u32);
    result.index = random.int(u32);
    result.level = 0;
    result.muted = false;
    result.name = encoder.random_string(random);
    result.owner_module = pulse.index_invalid;
    result.state = .unknown;

    encoder.put_tagged(u32, 'L', result.index);
    encoder.put_string(result.name);
    encoder.put_tagged(u32, 'L', random.int(u32));
    encoder.put_tagged(u32, 'L', random.int(u32));
    encoder.put_tagged(u32, 'L', result.device);
    encoder.put_sample_spec(random);
    encoder.put_channel_map(random);

    if (kind == .sink_input) _ = encoder.put_cvolume(random, random_channels(random));

    encoder.put_tagged(u64, 'U', random.int(u64));
    encoder.put_tagged(u64, 'U', random.int(u64));
    encoder.put_string(encoder.random_string(random));
    encoder.put_string(encoder.random_string(random));

    if (kind == .sink_input) {
        if (version >= 11) encoder.put_boolean(random.boolean());
    }

    if (version >= 13) encoder.put_proplist(random);

    if (version >= 19) {
        result.corked = random.boolean();
        encoder.put_boolean(result.corked);
    }

    switch (kind) {
        .sink_input => sink_input_tail_encode(encoder, random, version),
        .source_output => source_output_tail_encode(encoder, random, version),
        .sink, .source => unreachable,
    }

    return result;
}

fn sink_input_tail_encode(encoder: *Encoder, random: std.Random, version: u32) void {
    if (version >= 20) {
        encoder.put_boolean(random.boolean());
        encoder.put_boolean(random.boolean());
    }

    if (version >= 21) encoder.put_format_info(random);
}

fn source_output_tail_encode(encoder: *Encoder, random: std.Random, version: u32) void {
    if (version < 22) return;

    _ = encoder.put_cvolume(random, random_channels(random));

    encoder.put_boolean(random.boolean());
    encoder.put_boolean(random.boolean());
    encoder.put_boolean(random.boolean());
    encoder.put_format_info(random);
}

fn random_channels(random: std.Random) u8 {
    const result = random.intRangeAtMost(u8, 1, tag.channels_max);

    assert(result > 0);

    return result;
}

fn random_state(random: std.Random) u32 {
    const result: u32 = switch (random.uintLessThan(u32, 8)) {
        0 => 0,
        1 => 1,
        2 => 2,
        3 => 3,
        4 => 0xffff_ffff,
        5 => 0xffff_fffe,
        6 => 0xffff_fffd,
        else => random.int(u32),
    };

    return result;
}

fn state_expected(raw: u32) State {
    const result: State = switch (raw) {
        0 => .running,
        1 => .idle,
        2 => .suspended,
        else => .unknown,
    };

    return result;
}

fn formats_from(kind: Kind) u32 {
    const result: u32 = switch (kind) {
        .sink => 21,
        .source => 22,
        .sink_input, .source_output => unreachable,
    };

    return result;
}

fn check_records(bytes: []const u8, kind: Kind, version: u32, expected: []const Expected) !void {
    assert(bytes.len > 0);
    assert(expected.len > 0);

    var reader = tag.Reader.init(bytes);

    for (expected) |*record| {
        try check_record(&reader, kind, version, record);
    }

    try testing.expect(reader.is_empty());
}

fn check_record(reader: *tag.Reader, kind: Kind, version: u32, expected: *const Expected) !void {
    switch (kind) {
        .sink, .source => {
            const device = try pulse.read_device(reader, version, formats_from(kind));

            try testing.expectEqual(expected.index, device.index);
            try testing.expectEqualStrings(expected.name orelse "", device.get_name());

            try testing.expectEqualStrings(
                expected.description orelse "",
                device.get_description(),
            );

            try testing.expectEqual(expected.channels, device.channels);
            try testing.expectEqual(expected.level, device.volume);
            try testing.expectEqual(expected.muted, device.muted);
            try testing.expectEqual(expected.owner_module, device.owner_module);
            try testing.expectEqual(expected.state, device.state);
            try testing.expectEqual(@as(u32, 0), device.streams_uncorked);
        },
        .sink_input, .source_output => {
            const stream = try stream_read(reader, kind, version);

            try testing.expectEqual(expected.device, stream.device);
            try testing.expectEqual(expected.corked, stream.corked);
        },
    }
}

fn stream_read(reader: *tag.Reader, kind: Kind, version: u32) tag.Error!pulse.StreamInfo {
    const result = switch (kind) {
        .sink_input => try pulse.read_sink_input(reader, version),
        .source_output => try pulse.read_source_output(reader, version),
        .sink, .source => unreachable,
    };

    return result;
}

fn parse(bytes: []const u8, kind: Kind, version: u32) tag.Error!usize {
    assert(bytes.len <= encoded_bytes_max);

    var reader = tag.Reader.init(bytes);

    switch (kind) {
        .sink, .source => _ = try pulse.read_device(&reader, version, formats_from(kind)),
        .sink_input, .source_output => _ = try stream_read(&reader, kind, version),
    }

    assert(reader.offset <= bytes.len);

    return reader.offset;
}

fn check_truncated(random: std.Random, record: []const u8, kind: Kind, version: u32) !void {
    assert(record.len > 0);

    const length = random.uintLessThan(usize, record.len);
    const truncated = parse(record[0..length], kind, version);

    try testing.expect(std.meta.isError(truncated));
    try testing.expectEqual(record.len, try parse(record, kind, version));
}

fn check_noise(
    random: std.Random,
    storage: *[encoded_bytes_max]u8,
    bytes: []const u8,
    kind: Kind,
    version: u32,
) !void {
    assert(bytes.len <= encoded_bytes_max);

    var length = bytes.len;

    if (random.uintLessThan(u32, noise_odds) == 0) {
        length = random.uintAtMost(usize, encoded_bytes_max);

        random.bytes(storage[0..length]);
    } else {
        @memcpy(storage[0..length], bytes);

        const flips = random.intRangeAtMost(u32, 1, 4);

        for (0..flips) |_| {
            storage[random.uintLessThan(usize, length)] = random.int(u8);
        }
    }

    const consumed = parse(storage[0..length], kind, version) catch |err| switch (err) {
        error.Overflow, error.Truncated, error.Unexpected => return,
    };

    try testing.expect(consumed <= length);
}

fn check_attach(list: *pulse.DeviceList, random: std.Random) !void {
    const count = random.uintAtMost(u32, devices_attached_max);
    var model: [devices_attached_max]u32 = @splat(0);

    list.count = count;

    for (list.items[0..count], 0..) |*device, index| {
        device.index = @intCast(index * 2);
        device.streams_uncorked = 0;
    }

    const streams = random.uintAtMost(u32, streams_attached_max);

    for (0..streams) |_| {
        const stream: pulse.StreamInfo = .{
            .corked = random.boolean(),
            .device = random.uintAtMost(u32, 2 * devices_attached_max),
        };

        list.attach(stream);

        if (stream.corked) continue;
        if (stream.device % 2 != 0) continue;

        const slot = stream.device / 2;

        if (slot < count) model[slot] += 1;
    }

    for (list.items[0..count], 0..) |*device, index| {
        try testing.expectEqual(model[index], device.streams_uncorked);
    }
}

test "the device and stream record fuzzer holds for the smoke seed" {
    try main(testing.allocator, .{ .events_max = fuzz.events_max_smoke, .seed = fuzz.seed_smoke });
}
