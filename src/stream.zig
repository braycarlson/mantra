const std = @import("std");

const device_module = @import("device.zig");

const assert = std.debug.assert;

const Direction = device_module.Direction;

pub const Stream = struct {
    pub const Handle = enum(u8) { _ };

    pub const Options = struct {
        channels: u8,
        device: []const u8,
        direction: Direction,
        name: []const u8,

        pub fn is_valid(options: *const Options) bool {
            if (!options.direction.is_valid()) return false;
            if (options.channels == 0) return false;
            if (options.channels > channels_max) return false;
            if (options.device.len > device_module.id_bytes_max) return false;
            if (options.name.len == 0) return false;

            return options.name.len <= name_bytes_max;
        }

        pub fn frame_bytes(options: *const Options) u32 {
            assert(options.channels > 0);
            assert(options.channels <= channels_max);

            const result = @as(u32, options.channels) * sample_bytes;

            assert(result >= sample_bytes);

            return result;
        }
    };

    pub const Status = struct {
        available: u32,
        killed: bool,
        overflows: u32,
        requested: u32,
        underflows: u32,
    };
};

pub const Module = enum(u32) { _ };

pub const Owner = union(enum) {
    module: Module,
    none,
};

pub const channels_max: u8 = 2;
pub const count_max: u32 = 6;
pub const fragment_frames: u32 = 480;
pub const name_bytes_max: u32 = 128;
pub const ring_samples: u32 = 16384;
pub const sample_bytes: u32 = 4;
pub const sample_rate: u32 = 48000;

comptime {
    assert(channels_max == 2);
    assert(count_max > 0);
    assert(count_max <= std.math.maxInt(u8));
    assert(fragment_frames * 100 == sample_rate);
    assert(ring_samples % channels_max == 0);
    assert(ring_samples >= 4 * fragment_frames * channels_max);
}

const testing = std.testing;

test "stream options need a name, a direction, and one or two channels" {
    var options: Stream.Options = .{
        .channels = 1,
        .device = "",
        .direction = .capture,
        .name = "Microphone",
    };

    try testing.expect(options.is_valid());
    try testing.expectEqual(@as(u32, 4), options.frame_bytes());

    options.channels = 2;

    try testing.expectEqual(@as(u32, 8), options.frame_bytes());

    options.channels = 3;

    try testing.expect(!options.is_valid());

    options.channels = 1;
    options.name = "";

    try testing.expect(!options.is_valid());
}
