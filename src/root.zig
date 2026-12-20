const std = @import("std");

const device_module = @import("device.zig");
const mixer_module = @import("mixer.zig");
const platform = @import("platform.zig");
const stream_module = @import("stream.zig");

pub const CapacityError = device_module.CapacityError;
pub const Capabilities = platform.Capabilities;
pub const Descriptor = platform.Descriptor;
pub const Device = device_module.Device;
pub const Direction = device_module.Direction;
pub const Error = CapacityError || PlatformError || RequestError;
pub const Fake = platform.Fake;
pub const Mixer = MixerType(platform.Native);
pub const MixerType = mixer_module.MixerType;
pub const Module = stream_module.Module;
pub const Owner = stream_module.Owner;
pub const PlatformError = platform.PlatformError;
pub const RequestError = device_module.RequestError;
pub const Stream = stream_module.Stream;

pub const limits = struct {
    pub const device_count_max = device_module.count_max;
    pub const id_bytes_max = device_module.id_bytes_max;
    pub const name_bytes_max = device_module.name_bytes_max;
    pub const stream_channels_max = stream_module.channels_max;
    pub const stream_count_max = stream_module.count_max;
    pub const stream_fragment_frames = stream_module.fragment_frames;
    pub const stream_name_bytes_max = stream_module.name_bytes_max;
    pub const stream_ring_samples = stream_module.ring_samples;
    pub const stream_sample_rate = stream_module.sample_rate;
    pub const volume_fraction_max = platform.volume_fraction_max;
    pub const volume_fraction_min = platform.volume_fraction_min;
};

const testing = std.testing;

test Error {
    var mixer: MixerType(Fake) = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const absent = try Device.Id.init(.capture, "absent");
    const asked: RequestError = error.DeviceUnknown;
    const failure: Error = asked;

    try testing.expectError(asked, mixer.mute(&absent));
    try testing.expectError(failure, mixer.is_muted(&absent));

    mixer.platform.fault.arm(.devices_enumerate);

    var list = Device.List.init();

    const refused: PlatformError = error.CallFailed;

    try testing.expectError(refused, mixer.enumerate(&list, .render));
}

test limits {
    try testing.expect(limits.name_bytes_max < limits.id_bytes_max);
    try testing.expect(limits.device_count_max > 0);
    try testing.expect(limits.volume_fraction_min < limits.volume_fraction_max);
    try testing.expect(limits.stream_count_max > 0);
    try testing.expectEqual(@as(u32, 48000), limits.stream_sample_rate);
}

test Module {
    var mixer: MixerType(Fake) = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const module = try mixer.load_module("module-null-sink", "sink_name=probe");

    try mixer.unload_module(module);
    try testing.expectError(error.ModuleRefused, mixer.unload_module(module));
}

test Stream {
    var mixer: MixerType(Fake) = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const options: Stream.Options = .{
        .channels = 1,
        .device = "",
        .direction = .capture,
        .name = "Probe",
    };

    const handle = try mixer.open_stream(&options);
    var samples: [16]f32 = undefined;

    try testing.expectEqual(@as(u32, 0), mixer.read_stream(handle, &samples));
    try mixer.close_stream(handle);
}

test "the root surface resolves on the native and the fake backend" {
    const capabilities = Mixer.capabilities;
    const gated = capabilities.modules and capabilities.states and capabilities.streams;

    if (comptime gated) {
        testing.refAllDecls(Mixer);
    }

    testing.refAllDecls(@This());
    testing.refAllDecls(limits);
    testing.refAllDecls(MixerType(Fake));
}
