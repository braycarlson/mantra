const std = @import("std");

const device_module = @import("../device.zig");
const Events = @import("linux/events.zig");
const interface = @import("interface.zig");
const pulse = @import("linux/pulse.zig");
const stream_module = @import("../stream.zig");
const Streams = @import("linux/streams.zig");
const sync = @import("linux/sync.zig");

const assert = std.debug.assert;

const CapacityError = device_module.CapacityError;
const Descriptor = interface.Descriptor;
const Device = device_module.Device;
const Direction = device_module.Direction;
const Listener = interface.Listener;
const Module = stream_module.Module;
const Owner = stream_module.Owner;
const PlatformError = interface.PlatformError;
const RequestError = device_module.RequestError;
const Stream = stream_module.Stream;
const VolumeLevel = interface.VolumeLevel;

connection: pulse.Connection,
events: Events,
mutex: sync.Mutex,
streams: Streams,

const Linux = @This();
pub const Options = struct {};
pub const capabilities: interface.Capabilities = .{
    .modules = true,
    .states = true,
    .streams = true,
};
pub const client_name = "mantra";

comptime {
    assert(client_name.len > 0);

    interface.assert_backend(Linux);
}

pub fn init(linux: *Linux, _: Options) PlatformError!void {
    linux.connection.init();
    linux.events.init();
    linux.mutex = .{};
    linux.streams.init();

    linux.connection.open(client_name) catch |err| {
        return to_platform_error(err);
    };

    assert(linux.connection.is_open());
    assert(!linux.events.is_subscribed());
}

pub fn deinit(linux: *Linux) void {
    assert(linux.connection.is_open());

    linux.events.unsubscribe();
    linux.streams.deinit();

    linux.mutex.lock();
    defer linux.mutex.unlock();

    linux.connection.close();

    assert(!linux.connection.is_open());
    assert(!linux.events.is_subscribed());
}

pub fn devices_enumerate(
    linux: *Linux,
    list: *Device.List,
    direction: Direction,
) (CapacityError || PlatformError)!void {
    assert(direction.is_valid());

    const connection = linux.acquire();
    defer linux.release();

    var raw = pulse.DeviceList{};

    connection.list(list_command(direction), &raw) catch |err| {
        return to_list_error(err);
    };

    connection.count_streams(stream_command(direction), &raw) catch |err| {
        return to_list_error(err);
    };

    var defaults = pulse.Defaults{};

    connection.defaults(&defaults) catch |err| {
        return to_platform_error(err);
    };

    const chosen = default_name(direction, &defaults);

    list.clear();

    for (raw.slice()) |device| {
        const name = device.get_name();

        if (name.len == 0) {
            continue;
        }

        const id = Device.Id.init(direction, name) catch {
            continue;
        };

        const label = if (device.description_len > 0) device.get_description() else name;
        const is_default = std.mem.eql(u8, name, chosen);
        const options: Device.Options = .{ .is_default = is_default, .state = state_of(&device) };

        try list.append(Device.init(id, label, options));
    }

    assert(list.count <= raw.count);
}

pub fn devices_default(
    linux: *Linux,
    direction: Direction,
) (CapacityError || PlatformError || RequestError)!Device.Id {
    assert(direction.is_valid());

    const connection = linux.acquire();
    defer linux.release();

    var defaults = pulse.Defaults{};

    connection.defaults(&defaults) catch |err| {
        return to_platform_error(err);
    };

    const name = default_name(direction, &defaults);

    if (name.len == 0) {
        return error.DefaultMissing;
    }

    const result = try Device.Id.init(direction, name);

    assert(result.is_valid());

    return result;
}

pub fn devices_set_default(
    linux: *Linux,
    id: *const Device.Id,
) (PlatformError || RequestError)!void {
    assert(id.is_valid());

    const connection = linux.acquire();
    defer linux.release();

    connection.set_default(default_command(id.direction), id.slice()) catch |err| {
        return to_call_error(err);
    };
}

pub fn control_is_muted(linux: *Linux, id: *const Device.Id) (PlatformError || RequestError)!bool {
    assert(id.is_valid());

    const device = try linux.lookup(id);
    return device.muted;
}

pub fn control_set_mute(
    linux: *Linux,
    id: *const Device.Id,
    muted: bool,
) (PlatformError || RequestError)!void {
    assert(id.is_valid());

    const connection = linux.acquire();
    defer linux.release();

    connection.set_mute(mute_command(id.direction), id.slice(), muted) catch |err| {
        return to_call_error(err);
    };
}

pub fn control_get_state(
    linux: *Linux,
    id: *const Device.Id,
) (PlatformError || RequestError)!Device.State {
    assert(id.is_valid());

    const connection = linux.acquire();
    defer linux.release();

    var raw = pulse.DeviceList{};

    connection.list(list_command(id.direction), &raw) catch |err| switch (err) {
        pulse.Error.Exhausted => {},
        else => return to_call_error(err),
    };

    connection.count_streams(stream_command(id.direction), &raw) catch |err| {
        return to_platform_error(err);
    };

    const device = raw.find(id.slice()) orelse return error.DeviceUnknown;
    const result = state_of(device);

    assert(result.is_valid());

    return result;
}

pub fn control_get_volume(linux: *Linux, id: *const Device.Id) (PlatformError || RequestError)!f32 {
    assert(id.is_valid());

    const device = try linux.lookup(id);
    const result = pulse.from_pulse_volume(device.volume);

    assert(result >= interface.volume_fraction_min);
    assert(result <= interface.volume_fraction_max);

    return result;
}

pub fn control_set_volume(
    linux: *Linux,
    id: *const Device.Id,
    level: VolumeLevel,
) (PlatformError || RequestError)!void {
    assert(id.is_valid());

    const device = try linux.lookup(id);

    assert(device.channels > 0);

    const connection = linux.acquire();
    defer linux.release();

    connection.set_volume(
        volume_command(id.direction),
        id.slice(),
        device.channels,
        pulse.to_pulse_volume(interface.clamp_volume(level)),
    ) catch |err| {
        return to_call_error(err);
    };
}

pub fn events_subscribe(linux: *Linux, listener: Listener, context: *anyopaque) PlatformError!void {
    assert(linux.connection.is_open());

    linux.events.subscribe(listener, context) catch |err| switch (err) {
        error.ThreadSpawnFailed => return error.ThreadSpawnFailed,
        else => |failure| return to_platform_error(failure),
    };
}

pub fn events_unsubscribe(linux: *Linux) void {
    linux.events.unsubscribe();

    assert(!linux.events.is_subscribed());
}

pub fn events_is_subscribed(linux: *Linux) bool {
    return linux.events.is_subscribed();
}

pub fn modules_load(
    linux: *Linux,
    name: []const u8,
    arguments: []const u8,
) (PlatformError || RequestError)!Module {
    assert(name.len > 0);
    assert(arguments.len < pulse.payload_bytes_max);

    const connection = linux.acquire();
    defer linux.release();

    const index = connection.load_module(name, arguments) catch |err| {
        return to_module_error(err);
    };

    assert(index != pulse.index_invalid);

    return @fromBackingInt(index);
}

pub fn modules_owner(
    linux: *Linux,
    id: *const Device.Id,
) (PlatformError || RequestError)!Owner {
    assert(id.is_valid());

    const connection = linux.acquire();
    defer linux.release();

    var raw = pulse.DeviceList{};

    connection.list(list_command(id.direction), &raw) catch |err| switch (err) {
        pulse.Error.Exhausted => {},
        else => return to_call_error(err),
    };

    const device = raw.find(id.slice()) orelse return error.DeviceUnknown;

    if (device.owner_module == pulse.index_invalid) return .none;

    const result: Owner = .{ .module = @fromBackingInt(device.owner_module) };

    assert(@backingInt(result.module) != pulse.index_invalid);

    return result;
}

pub fn modules_unload(linux: *Linux, module: Module) (PlatformError || RequestError)!void {
    assert(@backingInt(module) != pulse.index_invalid);

    const connection = linux.acquire();
    defer linux.release();

    connection.unload_module(@backingInt(module)) catch |err| {
        return to_module_error(err);
    };
}

pub fn streams_open(
    linux: *Linux,
    options: *const Stream.Options,
) (CapacityError || PlatformError || RequestError)!Stream.Handle {
    assert(options.is_valid());

    const result = linux.streams.open(options) catch |err| switch (err) {
        error.StreamsExhausted => return error.StreamsExhausted,
        error.Refused => return error.DeviceUnknown,
        else => |failure| return to_platform_error(failure),
    };

    assert(@backingInt(result) < stream_module.count_max);

    return result;
}

pub fn streams_close(linux: *Linux, handle: Stream.Handle) PlatformError!void {
    assert(@backingInt(handle) < stream_module.count_max);

    linux.streams.close(handle) catch |err| switch (err) {
        error.StreamsExhausted => unreachable,
        else => |failure| return to_platform_error(failure),
    };
}

pub fn streams_pump(linux: *Linux) PlatformError!void {
    assert(linux.connection.is_open());

    linux.streams.pump() catch |err| switch (err) {
        error.StreamsExhausted => unreachable,
        else => |failure| return to_platform_error(failure),
    };
}

pub fn streams_read(linux: *Linux, handle: Stream.Handle, samples: []f32) u32 {
    assert(@backingInt(handle) < stream_module.count_max);
    assert(samples.len <= std.math.maxInt(u32));

    const result = linux.streams.read(handle, samples);

    assert(result <= samples.len);

    return result;
}

pub fn streams_write(linux: *Linux, handle: Stream.Handle, samples: []const f32) PlatformError!u32 {
    assert(@backingInt(handle) < stream_module.count_max);
    assert(samples.len <= std.math.maxInt(u32));

    const result = linux.streams.write(handle, samples) catch |err| switch (err) {
        error.StreamsExhausted => unreachable,
        else => |failure| return to_platform_error(failure),
    };

    assert(result <= samples.len);

    return result;
}

pub fn streams_status(linux: *Linux, handle: Stream.Handle) Stream.Status {
    assert(@backingInt(handle) < stream_module.count_max);

    const result = linux.streams.status(handle);

    assert(result.available <= stream_module.ring_samples);

    return result;
}

pub fn streams_descriptor(linux: *Linux) ?Descriptor {
    assert(linux.connection.is_open());

    const result = linux.streams.descriptor();

    if (result) |handle| assert(handle >= 0);

    return result;
}

fn acquire(linux: *Linux) *pulse.Connection {
    linux.mutex.lock();

    assert(linux.connection.is_open());

    return &linux.connection;
}

fn release(linux: *Linux) void {
    linux.mutex.unlock();
}

fn lookup(linux: *Linux, id: *const Device.Id) (PlatformError || RequestError)!pulse.Device {
    assert(id.is_valid());

    const connection = linux.acquire();
    defer linux.release();

    var raw = pulse.DeviceList{};

    connection.list(list_command(id.direction), &raw) catch |err| switch (err) {
        pulse.Error.Exhausted => {},
        else => return to_call_error(err),
    };

    const device = raw.find(id.slice()) orelse return error.DeviceUnknown;
    return device.*;
}

fn state_of(device: *const pulse.Device) Device.State {
    assert(device.state.is_valid());
    assert(device.streams_uncorked <= pulse.streams_max);

    if (device.streams_uncorked > 0) return .running;

    const result: Device.State = switch (device.state) {
        .running => .idle,
        .idle, .suspended, .unknown => device.state,
    };

    return result;
}

fn default_name(direction: Direction, defaults: *const pulse.Defaults) []const u8 {
    const result = switch (direction) {
        .capture => defaults.get_source(),
        .render => defaults.get_sink(),
    };

    return result;
}

fn to_platform_error(err: pulse.Error) PlatformError {
    const result: PlatformError = switch (err) {
        pulse.Error.Auth, pulse.Error.Refused => error.AccessDenied,
        pulse.Error.Connect => error.ServiceUnavailable,
        pulse.Error.Exhausted, pulse.Error.Overflow, pulse.Error.Protocol => error.ReplyInvalid,
        pulse.Error.Transport => error.ConnectionLost,
    };

    return result;
}

fn to_list_error(err: pulse.Error) (CapacityError || PlatformError) {
    const result: (CapacityError || PlatformError) = switch (err) {
        pulse.Error.Exhausted => error.DevicesExhausted,
        else => to_platform_error(err),
    };

    return result;
}

fn to_call_error(err: pulse.Error) (PlatformError || RequestError) {
    const result: (PlatformError || RequestError) = switch (err) {
        pulse.Error.Refused => error.DeviceUnknown,
        else => to_platform_error(err),
    };

    return result;
}

fn to_module_error(err: pulse.Error) (PlatformError || RequestError) {
    const result: (PlatformError || RequestError) = switch (err) {
        pulse.Error.Refused => error.ModuleRefused,
        else => to_platform_error(err),
    };

    return result;
}

fn list_command(direction: Direction) pulse.Command {
    const result: pulse.Command = switch (direction) {
        .capture => .get_source_info_list,
        .render => .get_sink_info_list,
    };

    return result;
}

fn stream_command(direction: Direction) pulse.Command {
    const result: pulse.Command = switch (direction) {
        .capture => .get_source_output_info_list,
        .render => .get_sink_input_info_list,
    };

    return result;
}

fn mute_command(direction: Direction) pulse.Command {
    const result: pulse.Command = switch (direction) {
        .capture => .set_source_mute,
        .render => .set_sink_mute,
    };

    return result;
}

fn volume_command(direction: Direction) pulse.Command {
    const result: pulse.Command = switch (direction) {
        .capture => .set_source_volume,
        .render => .set_sink_volume,
    };

    return result;
}

fn default_command(direction: Direction) pulse.Command {
    const result: pulse.Command = switch (direction) {
        .capture => .set_default_source,
        .render => .set_default_sink,
    };

    return result;
}

const testing = std.testing;

test "each direction maps to the source or sink half of the protocol" {
    try testing.expectEqual(pulse.Command.get_source_info_list, list_command(.capture));
    try testing.expectEqual(pulse.Command.get_sink_info_list, list_command(.render));
    try testing.expectEqual(pulse.Command.get_source_output_info_list, stream_command(.capture));
    try testing.expectEqual(pulse.Command.get_sink_input_info_list, stream_command(.render));
    try testing.expectEqual(pulse.Command.set_source_mute, mute_command(.capture));
    try testing.expectEqual(pulse.Command.set_sink_mute, mute_command(.render));
    try testing.expectEqual(pulse.Command.set_source_volume, volume_command(.capture));
    try testing.expectEqual(pulse.Command.set_sink_volume, volume_command(.render));
    try testing.expectEqual(pulse.Command.set_default_source, default_command(.capture));
    try testing.expectEqual(pulse.Command.set_default_sink, default_command(.render));
}

test "a transport failure is the platform's fault and a refusal names the device" {
    try testing.expectEqual(error.ServiceUnavailable, to_platform_error(pulse.Error.Connect));
    try testing.expectEqual(error.AccessDenied, to_platform_error(pulse.Error.Auth));
    try testing.expectEqual(error.AccessDenied, to_platform_error(pulse.Error.Refused));
    try testing.expectEqual(error.ConnectionLost, to_platform_error(pulse.Error.Transport));
    try testing.expectEqual(error.ReplyInvalid, to_platform_error(pulse.Error.Overflow));
    try testing.expectEqual(error.ReplyInvalid, to_platform_error(pulse.Error.Protocol));

    try testing.expectEqual(error.DevicesExhausted, to_list_error(pulse.Error.Exhausted));
    try testing.expectEqual(error.ConnectionLost, to_list_error(pulse.Error.Transport));

    try testing.expectEqual(error.DeviceUnknown, to_call_error(pulse.Error.Refused));
    try testing.expectEqual(error.ConnectionLost, to_call_error(pulse.Error.Transport));

    try testing.expectEqual(error.ModuleRefused, to_module_error(pulse.Error.Refused));
    try testing.expectEqual(error.ConnectionLost, to_module_error(pulse.Error.Transport));
}

test "the default name is read from the half of the defaults that matches" {
    var defaults = pulse.Defaults{};

    @memcpy(defaults.sink[0..5], "sink0");
    defaults.sink_len = 5;

    @memcpy(defaults.source[0..7], "source0");
    defaults.source_len = 7;

    try testing.expectEqualStrings("source0", default_name(.capture, &defaults));
    try testing.expectEqualStrings("sink0", default_name(.render, &defaults));
}

test "a device runs while an uncorked stream is attached, whatever the server reports" {
    const cases = [_]struct { Device.State, u32, Device.State }{
        .{ .suspended, 1, .running },
        .{ .idle, 2, .running },
        .{ .unknown, 1, .running },
        .{ .running, 1, .running },
        .{ .running, 0, .idle },
        .{ .idle, 0, .idle },
        .{ .suspended, 0, .suspended },
        .{ .unknown, 0, .unknown },
    };

    for (cases) |case| {
        const device: pulse.Device = .{ .state = case[0], .streams_uncorked = case[1] };

        try testing.expectEqual(case[2], state_of(&device));
    }
}
