const std = @import("std");

const device_module = @import("../device.zig");
const interface = @import("interface.zig");
const stream_module = @import("../stream.zig");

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

calls: [call_count]u32,
defaults: [direction_count]?u32,
entries: [entries_max]Entry,
entry_count: u32,
fault: Fault,
module_next: u32,
modules: [modules_max]ModuleEntry,
opened: bool,
streams: [stream_module.count_max]StreamEntry,
subscriber: ?Listener,
subscriber_context: ?*anyopaque,

const Fake = @This();

pub const Call = enum(u8) {
    control_get_state = 0,
    control_get_volume = 1,
    control_is_muted = 2,
    control_set_mute = 3,
    control_set_volume = 4,
    deinit = 5,
    devices_default = 6,
    devices_enumerate = 7,
    devices_set_default = 8,
    events_subscribe = 9,
    events_unsubscribe = 10,
    init = 11,
    modules_load = 12,
    modules_owner = 13,
    modules_unload = 14,
    streams_close = 15,
    streams_open = 16,
    streams_pump = 17,
    streams_write = 18,
};

pub const ModuleKind = enum(u8) {
    null_sink = 0,
    remap_source = 1,
};

pub const Name = struct {
    bytes: [device_module.id_bytes_max]u8,
    len: u16,

    pub fn set(name: *Name, text: []const u8) void {
        assert(text.len <= device_module.id_bytes_max);

        @memcpy(name.bytes[0..text.len], text);

        name.len = @intCast(text.len);

        assert(name.len == text.len);
    }

    pub fn slice(name: *const Name) []const u8 {
        assert(name.len <= device_module.id_bytes_max);

        return name.bytes[0..name.len];
    }
};

pub const ModuleEntry = struct {
    active: bool,
    index: u32,
    kind: ModuleKind,
    master: Name,
    name: Name,
};

pub const StreamEntry = struct {
    active: bool,
    channels: u8,
    device: Name,
    direction: Direction,
    killed: bool,
    overflows: u32,
    requested: u32,
    ring: [ring_samples]f32,
    ring_count: u32,
    ring_head: u32,
};

pub const Entry = struct {
    id: Device.Id,
    muted: bool,
    name: [device_module.name_bytes_max]u8,
    name_len: u16,
    state: Device.State,
    volume: f32,

    pub fn get_name(entry: *const Entry) []const u8 {
        assert(entry.name_len <= device_module.name_bytes_max);

        return entry.name[0..entry.name_len];
    }
};

pub const Fault = struct {
    armed: ?Call,

    pub fn arm(fault: *Fault, call: Call) void {
        fault.armed = call;

        assert(fault.armed.? == call);
    }

    pub fn should_fail(fault: *Fault, call: Call) bool {
        const armed = fault.armed orelse return false;

        if (armed != call) {
            return false;
        }

        fault.armed = null;

        assert(fault.armed == null);

        return true;
    }
};

pub const Options = struct {
    fault: ?Call = null,
};

pub const capabilities: interface.Capabilities = .{
    .modules = true,
    .states = true,
    .streams = true,
};

pub const call_count: u32 = @typeInfo(Call).@"enum".field_names.len;
pub const direction_count: u32 = 2;
pub const entries_max: u32 = device_module.count_max;
pub const module_index_first: u32 = 1;
pub const modules_max: u32 = 8;
pub const monitor_suffix = ".monitor";
pub const request_samples: u32 = 4 * stream_module.fragment_frames * stream_module.channels_max;
pub const ring_samples: u32 = 4096;
pub const state_default: Device.State = .suspended;
pub const volume_default: f32 = 0.5;

comptime {
    assert(entries_max > 0);
    assert(direction_count == 2);
    assert(call_count == 19);
    assert(state_default != .running);
    assert(modules_max > 0);
    assert(request_samples <= ring_samples);
    assert(volume_default >= interface.volume_fraction_min);
    assert(volume_default <= interface.volume_fraction_max);

    interface.assert_backend(Fake);
}

pub fn init(fake: *Fake, options: Options) PlatformError!void {
    comptime assert(@sizeOf(@TypeOf(options)) <= 16);

    fake.calls = @splat(0);
    fake.defaults = @splat(null);
    fake.entry_count = 0;
    fake.fault = .{ .armed = options.fault };
    fake.module_next = module_index_first;
    fake.opened = false;
    fake.subscriber = null;
    fake.subscriber_context = null;

    for (&fake.modules) |*module| {
        module.active = false;
    }

    for (&fake.streams) |*entry| {
        entry.active = false;
    }

    fake.install_script();
    fake.record(.init);

    if (fake.fault.should_fail(.init)) {
        return error.ServiceUnavailable;
    }

    fake.opened = true;

    assert(fake.entry_count > 0);
    assert(!fake.events_is_subscribed());
}

pub fn deinit(fake: *Fake) void {
    assert(fake.opened);

    fake.record(.deinit);
    fake.set_subscriber(null, null);
    fake.opened = false;

    assert(!fake.events_is_subscribed());
}

pub fn devices_enumerate(
    fake: *Fake,
    list: *Device.List,
    direction: Direction,
) (CapacityError || PlatformError)!void {
    assert(direction.is_valid());
    assert(fake.opened);

    fake.record(.devices_enumerate);

    if (fake.fault.should_fail(.devices_enumerate)) {
        return error.CallFailed;
    }

    try fake.fill(list, direction);
}

pub fn devices_default(
    fake: *Fake,
    direction: Direction,
) (CapacityError || PlatformError || RequestError)!Device.Id {
    assert(direction.is_valid());
    assert(fake.opened);

    fake.record(.devices_default);

    if (fake.fault.should_fail(.devices_default)) {
        return error.CallFailed;
    }

    const index = fake.default_index(direction) orelse return error.DefaultMissing;
    const result = fake.entry_at(index).id;

    assert(result.is_valid());
    assert(result.direction == direction);

    return result;
}

pub fn devices_set_default(fake: *Fake, id: *const Device.Id) (PlatformError || RequestError)!void {
    assert(id.is_valid());
    assert(fake.opened);

    fake.record(.devices_set_default);

    if (fake.fault.should_fail(.devices_set_default)) {
        return error.CallFailed;
    }

    const index = fake.index_of(id) orelse return error.DeviceUnknown;

    fake.set_default_index(id.direction, index);

    assert(fake.default_index(id.direction).? == index);
}

pub fn control_is_muted(fake: *Fake, id: *const Device.Id) (PlatformError || RequestError)!bool {
    assert(id.is_valid());

    fake.record(.control_is_muted);

    if (fake.fault.should_fail(.control_is_muted)) {
        return error.CallFailed;
    }

    const entry = try fake.lookup(id);
    return entry.muted;
}

pub fn control_set_mute(
    fake: *Fake,
    id: *const Device.Id,
    muted: bool,
) (PlatformError || RequestError)!void {
    assert(id.is_valid());

    fake.record(.control_set_mute);

    if (fake.fault.should_fail(.control_set_mute)) {
        return error.CallFailed;
    }

    const entry = try fake.lookup(id);

    entry.muted = muted;

    assert(entry.muted == muted);
}

pub fn control_get_state(
    fake: *Fake,
    id: *const Device.Id,
) (PlatformError || RequestError)!Device.State {
    assert(id.is_valid());

    fake.record(.control_get_state);

    if (fake.fault.should_fail(.control_get_state)) {
        return error.CallFailed;
    }

    const entry = try fake.lookup(id);
    const result = fake.state_of(entry);

    assert(result.is_valid());

    return result;
}

pub fn control_get_volume(fake: *Fake, id: *const Device.Id) (PlatformError || RequestError)!f32 {
    assert(id.is_valid());

    fake.record(.control_get_volume);

    if (fake.fault.should_fail(.control_get_volume)) {
        return error.CallFailed;
    }

    const entry = try fake.lookup(id);
    const result = interface.clamp_volume(entry.volume);

    assert(result >= interface.volume_fraction_min);
    assert(result <= interface.volume_fraction_max);

    return result;
}

pub fn control_set_volume(
    fake: *Fake,
    id: *const Device.Id,
    level: VolumeLevel,
) (PlatformError || RequestError)!void {
    assert(id.is_valid());

    fake.record(.control_set_volume);

    if (fake.fault.should_fail(.control_set_volume)) {
        return error.CallFailed;
    }

    const entry = try fake.lookup(id);

    entry.volume = interface.clamp_volume(level);

    assert(entry.volume >= interface.volume_fraction_min);
    assert(entry.volume <= interface.volume_fraction_max);
}

pub fn events_subscribe(fake: *Fake, listener: Listener, context: *anyopaque) PlatformError!void {
    assert(fake.opened);
    assert(!fake.events_is_subscribed());

    fake.record(.events_subscribe);

    if (fake.fault.should_fail(.events_subscribe)) {
        return error.CallFailed;
    }

    fake.set_subscriber(listener, context);

    assert(fake.events_is_subscribed());
}

pub fn events_unsubscribe(fake: *Fake) void {
    fake.record(.events_unsubscribe);
    fake.set_subscriber(null, null);

    assert(!fake.events_is_subscribed());
}

pub fn events_is_subscribed(fake: *Fake) bool {
    if (fake.subscriber == null) assert(fake.subscriber_context == null);

    return fake.subscriber != null;
}

pub fn modules_load(
    fake: *Fake,
    name: []const u8,
    arguments: []const u8,
) (PlatformError || RequestError)!Module {
    assert(fake.opened);
    assert(name.len > 0);
    assert(std.mem.findScalar(u8, arguments, 0) == null);

    fake.record(.modules_load);

    if (fake.fault.should_fail(.modules_load)) {
        return error.CallFailed;
    }

    const kind = module_kind_of(name) orelse return error.ModuleRefused;
    const slot = fake.module_free() orelse return error.ModuleRefused;
    const entry = &fake.modules[slot];

    switch (kind) {
        .null_sink => try fake.null_sink_load(entry, arguments),
        .remap_source => try fake.remap_source_load(entry, arguments),
    }

    entry.active = true;
    entry.index = fake.module_next;
    entry.kind = kind;
    fake.module_next += 1;

    assert(entry.index >= module_index_first);

    return @fromBackingInt(entry.index);
}

pub fn modules_owner(
    fake: *Fake,
    id: *const Device.Id,
) (PlatformError || RequestError)!Owner {
    assert(fake.opened);
    assert(id.is_valid());

    fake.record(.modules_owner);

    if (fake.fault.should_fail(.modules_owner)) {
        return error.CallFailed;
    }

    _ = try fake.lookup(id);

    for (&fake.modules) |*entry| {
        if (!entry.active) continue;
        if (!module_owns(entry, id)) continue;

        assert(entry.index >= module_index_first);

        return .{ .module = @fromBackingInt(entry.index) };
    }

    return .none;
}

pub fn modules_unload(fake: *Fake, module: Module) (PlatformError || RequestError)!void {
    assert(fake.opened);
    assert(@backingInt(module) >= module_index_first);

    fake.record(.modules_unload);

    if (fake.fault.should_fail(.modules_unload)) {
        return error.CallFailed;
    }

    const entry = fake.module_of(module) orelse return error.ModuleRefused;

    switch (entry.kind) {
        .null_sink => {
            var storage: [device_module.id_bytes_max]u8 = undefined;
            const monitor = monitor_name(&storage, entry.name.slice()) orelse unreachable;

            fake.device_drop(.render, entry.name.slice());
            fake.device_drop(.capture, monitor);
        },
        .remap_source => fake.device_drop(.capture, entry.name.slice()),
    }

    entry.active = false;

    assert(fake.module_of(module) == null);
}

pub fn streams_open(
    fake: *Fake,
    options: *const Stream.Options,
) (CapacityError || PlatformError || RequestError)!Stream.Handle {
    assert(fake.opened);
    assert(options.is_valid());

    fake.record(.streams_open);

    if (fake.fault.should_fail(.streams_open)) {
        return error.CallFailed;
    }

    const index = try fake.stream_device(options);
    const slot = fake.stream_free() orelse return error.StreamsExhausted;
    const device = fake.entry_at(index);
    const before = fake.state_of(device);
    const entry = &fake.streams[slot];

    entry.active = true;
    entry.channels = options.channels;
    entry.device.set(device.id.slice());
    entry.direction = options.direction;
    entry.killed = false;
    entry.overflows = 0;
    entry.requested = if (options.direction == .render) request_samples else 0;
    entry.ring_count = 0;
    entry.ring_head = 0;

    fake.emit_transition(device, before);

    assert(entry.active);
    assert(fake.state_of(device) == .running);

    return @fromBackingInt(@as(u8, @intCast(slot)));
}

pub fn streams_close(fake: *Fake, handle: Stream.Handle) PlatformError!void {
    assert(@backingInt(handle) < stream_module.count_max);

    const entry = fake.stream_of(handle);

    assert(entry.active);

    fake.record(.streams_close);

    const device = if (entry.killed) null else fake.device_of(entry);

    if (device) |value| assert(fake.state_of(value) == .running);

    entry.active = false;

    if (device) |value| fake.emit_transition(value, .running);

    if (fake.fault.should_fail(.streams_close)) {
        return error.CallFailed;
    }
}

pub fn streams_pump(fake: *Fake) PlatformError!void {
    assert(fake.opened);

    fake.record(.streams_pump);

    if (fake.fault.should_fail(.streams_pump)) {
        return error.CallFailed;
    }

    for (&fake.streams) |*entry| {
        if (!entry.active) continue;
        if (entry.direction != .render) continue;

        entry.requested = request_samples - request_samples % entry.channels;
    }
}

pub fn streams_read(fake: *Fake, handle: Stream.Handle, samples: []f32) u32 {
    assert(@backingInt(handle) < stream_module.count_max);
    assert(samples.len <= std.math.maxInt(u32));

    const entry = fake.stream_of(handle);

    assert(entry.direction == .capture);

    const whole = samples.len - samples.len % entry.channels;
    const taken: u32 = @intCast(@min(whole, entry.ring_count));

    for (samples[0..taken], 0..) |*sample, offset| {
        sample.* = entry.ring[(entry.ring_head + offset) % ring_samples];
    }

    entry.ring_head = (entry.ring_head + taken) % ring_samples;
    entry.ring_count -= taken;

    assert(taken <= samples.len);

    return taken;
}

pub fn streams_write(fake: *Fake, handle: Stream.Handle, samples: []const f32) PlatformError!u32 {
    assert(@backingInt(handle) < stream_module.count_max);

    const entry = fake.stream_of(handle);

    assert(entry.direction == .render);
    assert(samples.len % entry.channels == 0);

    fake.record(.streams_write);

    if (fake.fault.should_fail(.streams_write)) {
        return error.CallFailed;
    }

    if (entry.killed) return 0;

    const accepted: u32 = @intCast(@min(samples.len, entry.requested));

    entry.requested -= accepted;

    fake.deliver(entry, samples[0..accepted]);

    assert(accepted % entry.channels == 0);

    return accepted;
}

pub fn streams_status(fake: *Fake, handle: Stream.Handle) Stream.Status {
    assert(@backingInt(handle) < stream_module.count_max);

    const entry = fake.stream_of(handle);

    const result: Stream.Status = .{
        .available = entry.ring_count,
        .killed = entry.killed,
        .overflows = entry.overflows,
        .requested = entry.requested,
        .underflows = 0,
    };

    assert(result.available <= ring_samples);

    return result;
}

pub fn streams_descriptor(fake: *Fake) ?Descriptor {
    assert(fake.opened);

    return null;
}

pub fn add(fake: *Fake, direction: Direction, id_text: []const u8, name: []const u8) void {
    assert(direction.is_valid());
    assert(id_text.len > 0);
    assert(id_text.len <= device_module.id_bytes_max);
    assert(name.len > 0);
    assert(fake.entry_count < entries_max);

    const id = device_module.id_assume_valid(direction, id_text);
    const length: u16 = @intCast(@min(name.len, device_module.name_bytes_max));

    var entry = Entry{
        .id = id,
        .muted = false,
        .name = @splat(0),
        .name_len = length,
        .state = state_default,
        .volume = volume_default,
    };

    @memcpy(entry.name[0..length], name[0..length]);

    fake.entries[fake.entry_count] = entry;
    fake.entry_count += 1;

    assert(fake.entry_count <= entries_max);
}

pub fn remove(fake: *Fake, id: *const Device.Id) void {
    assert(id.is_valid());

    const index = fake.index_of(id) orelse return;

    assert(index < fake.entry_count);

    var cursor = index;

    while (cursor + 1 < fake.entry_count) : (cursor += 1) {
        assert(cursor + 1 < entries_max);

        fake.entries[cursor] = fake.entries[cursor + 1];
    }

    fake.entry_count -= 1;

    var slot: u32 = 0;

    while (slot < direction_count) : (slot += 1) {
        const current = fake.defaults[slot] orelse continue;

        if (current == index) {
            fake.defaults[slot] = null;

            continue;
        }

        if (current > index) {
            fake.defaults[slot] = current - 1;
        }
    }
}

pub fn set_state(
    fake: *Fake,
    id: *const Device.Id,
    state: Device.State,
) RequestError!void {
    assert(id.is_valid());
    assert(state.is_valid());

    const entry = try fake.lookup(id);
    const before = fake.state_of(entry);

    entry.state = state;

    fake.emit_transition(entry, before);

    assert(entry.state == state);
}

pub fn emit(fake: *const Fake, event: Device.Event, direction: ?Direction) void {
    assert(event.is_valid());

    const listener = fake.subscriber orelse return;
    const context = fake.subscriber_context orelse return;

    listener(context, event, direction);
}

pub fn count(fake: *const Fake) u32 {
    assert(fake.entry_count <= entries_max);

    return fake.entry_count;
}

pub fn count_of(fake: *const Fake, call: Call) u32 {
    const index = @backingInt(call);

    assert(index < call_count);

    return fake.calls[index];
}

pub fn entry_at(fake: *Fake, index: u32) *Entry {
    assert(index < fake.entry_count);
    assert(index < entries_max);

    return &fake.entries[index];
}

pub fn default_index(fake: *const Fake, direction: Direction) ?u32 {
    assert(direction.is_valid());

    return fake.defaults[@backingInt(direction)];
}

fn module_kind_of(name: []const u8) ?ModuleKind {
    assert(name.len > 0);

    if (std.mem.eql(u8, name, "module-null-sink")) return .null_sink;
    if (std.mem.eql(u8, name, "module-remap-source")) return .remap_source;

    return null;
}

fn argument_of(arguments: []const u8, key: []const u8) ?[]const u8 {
    assert(std.mem.findScalar(u8, arguments, 0) == null);
    assert(key.len > 0);
    assert(key[key.len - 1] == '=');

    var tokens = std.mem.tokenizeScalar(u8, arguments, ' ');
    var visited: u32 = 0;

    while (tokens.next()) |token| : (visited += 1) {
        assert(visited < arguments.len);

        if (std.mem.startsWith(u8, token, key)) {
            const value = token[key.len..];

            if (value.len > 0) return value;
        }
    }

    return null;
}

fn monitor_name(storage: *[device_module.id_bytes_max]u8, sink: []const u8) ?[]const u8 {
    assert(sink.len > 0);

    if (sink.len + monitor_suffix.len > storage.len) return null;

    @memcpy(storage[0..sink.len], sink);
    @memcpy(storage[sink.len..][0..monitor_suffix.len], monitor_suffix);

    return storage[0 .. sink.len + monitor_suffix.len];
}

fn null_sink_load(fake: *Fake, entry: *ModuleEntry, arguments: []const u8) RequestError!void {
    assert(std.mem.findScalar(u8, arguments, 0) == null);
    assert(!entry.active);

    const sink = argument_of(arguments, "sink_name=") orelse return error.ModuleRefused;
    var storage: [device_module.id_bytes_max]u8 = undefined;
    const monitor = monitor_name(&storage, sink) orelse return error.ModuleRefused;

    if (fake.entry_count + 2 > entries_max) return error.ModuleRefused;

    fake.add(.render, sink, sink);
    fake.add(.capture, monitor, monitor);
    entry.name.set(sink);
    entry.master.set("");
    fake.emit(.added, .render);
    fake.emit(.added, .capture);
}

fn remap_source_load(fake: *Fake, entry: *ModuleEntry, arguments: []const u8) RequestError!void {
    assert(std.mem.findScalar(u8, arguments, 0) == null);
    assert(!entry.active);

    const source = argument_of(arguments, "source_name=") orelse return error.ModuleRefused;
    const master = argument_of(arguments, "master=") orelse return error.ModuleRefused;
    const master_id = Device.Id.init(.capture, master) catch return error.ModuleRefused;

    if (fake.index_of(&master_id) == null) return error.ModuleRefused;
    if (source.len > device_module.id_bytes_max) return error.ModuleRefused;
    if (fake.entry_count + 1 > entries_max) return error.ModuleRefused;

    fake.add(.capture, source, source);
    entry.name.set(source);
    entry.master.set(master);
    fake.emit(.added, .capture);
}

fn module_owns(entry: *const ModuleEntry, id: *const Device.Id) bool {
    assert(entry.active);
    assert(id.is_valid());

    const name = id.slice();
    const own = entry.name.slice();

    switch (entry.kind) {
        .null_sink => {
            if (id.direction == .render) return std.mem.eql(u8, name, own);
            if (!std.mem.startsWith(u8, name, own)) return false;

            return std.mem.eql(u8, name[own.len..], monitor_suffix);
        },
        .remap_source => {
            if (id.direction != .capture) return false;

            return std.mem.eql(u8, name, own);
        },
    }
}

fn module_free(fake: *const Fake) ?u32 {
    assert(fake.modules.len == modules_max);

    for (&fake.modules, 0..) |*module, slot| {
        if (module.active) continue;

        const result: u32 = @intCast(slot);

        assert(result < modules_max);

        return result;
    }

    return null;
}

fn module_of(fake: *Fake, module: Module) ?*ModuleEntry {
    assert(@backingInt(module) >= module_index_first);

    for (&fake.modules) |*entry| {
        if (!entry.active) continue;
        if (entry.index == @backingInt(module)) return entry;
    }

    return null;
}

fn device_drop(fake: *Fake, direction: Direction, name: []const u8) void {
    assert(name.len > 0);
    assert(name.len <= device_module.id_bytes_max);
    assert(direction.is_valid());

    const id = device_module.id_assume_valid(direction, name);

    fake.remove(&id);
    fake.emit(.removed, direction);

    for (&fake.streams) |*entry| {
        if (!entry.active) continue;
        if (entry.direction != direction) continue;
        if (std.mem.eql(u8, entry.device.slice(), name)) entry.killed = true;
    }
}

fn stream_device(fake: *Fake, options: *const Stream.Options) RequestError!u32 {
    assert(options.is_valid());

    if (options.device.len == 0) {
        const result = fake.default_index(options.direction) orelse return error.DefaultMissing;

        assert(result < fake.entry_count);

        return result;
    }

    const id = Device.Id.init(options.direction, options.device) catch return error.DeviceUnknown;
    const result = fake.index_of(&id) orelse return error.DeviceUnknown;

    assert(fake.entry_at(result).id.eql(&id));

    return result;
}

fn stream_free(fake: *const Fake) ?u32 {
    assert(fake.streams.len == stream_module.count_max);

    for (&fake.streams, 0..) |*entry, slot| {
        if (entry.active) continue;

        const result: u32 = @intCast(slot);

        assert(result < stream_module.count_max);

        return result;
    }

    return null;
}

fn state_of(fake: *const Fake, device: *const Entry) Device.State {
    assert(device.id.is_valid());
    assert(device.state.is_valid());

    for (&fake.streams) |*entry| {
        if (!entry.active) continue;
        if (entry.killed) continue;
        if (entry.direction != device.id.direction) continue;
        if (std.mem.eql(u8, entry.device.slice(), device.id.slice())) return .running;
    }

    return device.state;
}

fn device_of(fake: *Fake, stream: *const StreamEntry) ?*Entry {
    assert(stream.active);
    assert(stream.device.len > 0);

    var index: u32 = 0;

    while (index < fake.entry_count) : (index += 1) {
        const entry = &fake.entries[index];

        if (entry.id.direction != stream.direction) continue;
        if (std.mem.eql(u8, entry.id.slice(), stream.device.slice())) return entry;
    }

    return null;
}

fn emit_transition(fake: *const Fake, device: *const Entry, before: Device.State) void {
    assert(device.id.is_valid());
    assert(before.is_valid());

    const after = fake.state_of(device);

    if (after == before) return;

    fake.emit(.state_changed, device.id.direction);
}

fn stream_of(fake: *Fake, handle: Stream.Handle) *StreamEntry {
    assert(@backingInt(handle) < stream_module.count_max);
    assert(fake.streams[@backingInt(handle)].active);

    return &fake.streams[@backingInt(handle)];
}

fn deliver(fake: *Fake, source: *const StreamEntry, samples: []const f32) void {
    assert(source.direction == .render);
    assert(samples.len % source.channels == 0);

    var storage: [device_module.id_bytes_max]u8 = undefined;
    const monitor = monitor_name(&storage, source.device.slice()) orelse return;

    for (&fake.streams) |*entry| {
        if (!entry.active) continue;
        if (entry.direction != .capture) continue;
        if (entry.channels != source.channels) continue;
        if (!fake.listens(entry, monitor)) continue;

        ring_push(entry, samples);
    }
}

fn listens(fake: *const Fake, entry: *const StreamEntry, monitor: []const u8) bool {
    assert(entry.direction == .capture);
    assert(monitor.len > 0);

    const device = entry.device.slice();

    if (std.mem.eql(u8, device, monitor)) return true;

    for (&fake.modules) |*module| {
        if (!module.active) continue;
        if (module.kind != .remap_source) continue;
        if (!std.mem.eql(u8, module.name.slice(), device)) continue;
        if (std.mem.eql(u8, module.master.slice(), monitor)) return true;
    }

    return false;
}

fn ring_push(entry: *StreamEntry, samples: []const f32) void {
    assert(samples.len <= std.math.maxInt(u32));
    assert(entry.direction == .capture);
    assert(entry.ring_count <= ring_samples);

    const room = ring_samples - entry.ring_count;
    const accepted: u32 = @intCast(@min(samples.len, room));

    for (samples[0..accepted], 0..) |sample, offset| {
        entry.ring[(entry.ring_head + entry.ring_count + offset) % ring_samples] = sample;
    }

    entry.ring_count += accepted;

    if (accepted < samples.len) entry.overflows += 1;

    assert(entry.ring_count <= ring_samples);
}

fn install_script(fake: *Fake) void {
    assert(fake.entry_count == 0);

    fake.add(.capture, "fake-capture-0", "Fake Microphone");
    fake.add(.capture, "fake-capture-1", "Fake Headset Microphone");
    fake.add(.render, "fake-render-0", "Fake Speakers");
    fake.add(.render, "fake-render-1", "Fake Headphones");

    fake.set_default_index(.capture, 0);
    fake.set_default_index(.render, 2);

    assert(fake.entry_count == 4);
}

fn record(fake: *Fake, call: Call) void {
    const index = @backingInt(call);

    assert(index < call_count);

    fake.calls[index] += 1;
}

fn fill(fake: *const Fake, list: *Device.List, direction: Direction) CapacityError!void {
    assert(direction.is_valid());

    list.clear();

    const chosen = fake.default_index(direction);

    var index: u32 = 0;

    while (index < fake.entry_count) : (index += 1) {
        assert(index < entries_max);

        const entry = &fake.entries[index];

        if (entry.id.direction != direction) {
            continue;
        }

        const is_default = chosen != null and chosen.? == index;
        const state = fake.state_of(entry);
        const options: Device.Options = .{ .is_default = is_default, .state = state };

        try list.append(Device.init(entry.id, entry.get_name(), options));
    }

    assert(list.count <= entries_max);
}

fn index_of(fake: *const Fake, id: *const Device.Id) ?u32 {
    assert(id.is_valid());

    var index: u32 = 0;

    while (index < fake.entry_count) : (index += 1) {
        assert(index < entries_max);

        if (fake.entries[index].id.eql(id)) {
            return index;
        }
    }

    return null;
}

fn lookup(fake: *Fake, id: *const Device.Id) RequestError!*Entry {
    assert(fake.opened);
    assert(id.is_valid());

    const index = fake.index_of(id) orelse return error.DeviceUnknown;
    return fake.entry_at(index);
}

fn set_default_index(fake: *Fake, direction: Direction, index: u32) void {
    assert(direction.is_valid());
    assert(index < fake.entry_count);

    fake.defaults[@backingInt(direction)] = index;
}

fn set_subscriber(fake: *Fake, listener: ?Listener, context: ?*anyopaque) void {
    if (listener != null) assert(context != null);
    if (listener == null) assert(context == null);

    fake.subscriber = listener;
    fake.subscriber_context = context;
}

const testing = std.testing;

test "init installs the script and opens the fake" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    try testing.expectEqual(@as(u32, 4), fake.count());
    try testing.expect(fake.opened);
    try testing.expectEqual(@as(u32, 1), fake.count_of(.init));
    try testing.expect(fake.default_index(.capture) != null);
    try testing.expect(fake.default_index(.render) != null);
}

test "removing an entry shifts the defaults that sat behind it" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    const removed = fake.entry_at(0).id;

    fake.remove(&removed);

    try testing.expectEqual(@as(u32, 3), fake.count());
    try testing.expectEqual(@as(?u32, null), fake.default_index(.capture));
    try testing.expectEqual(@as(?u32, 1), fake.default_index(.render));
}

test "a scripted failure fires once, and only for its own call" {
    var fault: Fault = .{ .armed = null };

    fault.arm(.init);

    try testing.expect(!fault.should_fail(.deinit));
    try testing.expect(fault.should_fail(.init));
    try testing.expect(!fault.should_fail(.init));
}

test "lookup finds an installed device and names a missing one unknown" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    const id = fake.entry_at(0).id;
    const found = try fake.lookup(&id);

    try testing.expect(found.id.eql(&id));

    const absent = try Device.Id.init(.render, "fake.absent");

    try testing.expectError(error.DeviceUnknown, fake.lookup(&absent));
}

test "fill returns one direction and marks exactly one default" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    var list = Device.List.init();

    try fake.fill(&list, .render);

    try testing.expectEqual(@as(u32, 2), list.count);

    var marked: u32 = 0;

    for (list.slice()) |device| {
        try testing.expectEqual(Direction.render, device.id.direction);

        if (device.is_default) marked += 1;
    }

    try testing.expectEqual(@as(u32, 1), marked);
}

test "emit reaches the installed subscriber and stops once it is cleared" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    var witness = Witness{};

    try testing.expect(!fake.events_is_subscribed());

    fake.set_subscriber(Witness.observe, &witness);

    try testing.expect(fake.events_is_subscribed());

    fake.emit(.added, .render);

    try testing.expectEqual(@as(u32, 1), witness.seen);

    fake.set_subscriber(null, null);

    fake.emit(.added, .render);

    try testing.expectEqual(@as(u32, 1), witness.seen);
}

test "the fake records both halves of the lifecycle" {
    var fake: Fake = undefined;

    try fake.init(.{});

    try testing.expect(fake.opened);

    fake.deinit();

    try testing.expect(!fake.opened);
    try testing.expectEqual(@as(u32, 1), fake.count_of(.init));
    try testing.expectEqual(@as(u32, 1), fake.count_of(.deinit));
}

test "a scripted failure leaves the fake closed" {
    var fake: Fake = undefined;

    try testing.expectError(error.ServiceUnavailable, fake.init(.{ .fault = .init }));
    try testing.expect(!fake.opened);
}

test "deinit drops whatever subscriber was installed" {
    var fake: Fake = undefined;

    try fake.init(.{});

    var witness = Witness{};

    fake.set_subscriber(Witness.observe, &witness);

    try testing.expect(fake.events_is_subscribed());

    fake.deinit();

    try testing.expect(!fake.events_is_subscribed());
}

test "enumeration returns one direction at a time" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    var render = Device.List.init();
    var capture = Device.List.init();

    try fake.devices_enumerate(&render, .render);
    try fake.devices_enumerate(&capture, .capture);

    try testing.expectEqual(@as(u32, 2), render.count);
    try testing.expectEqual(@as(u32, 2), capture.count);
}

test "the default device follows whichever device was set" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    const first = try fake.devices_default(.render);
    const other = fake.entry_at(3).id;

    try fake.devices_set_default(&other);

    const moved = try fake.devices_default(.render);

    try testing.expect(!moved.eql(&first));
    try testing.expect(moved.eql(&other));
}

test "a device the script never installed is unknown" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    const absent = try Device.Id.init(.render, "fake.absent");

    try testing.expectError(error.DeviceUnknown, fake.devices_set_default(&absent));
}

test "mute and volume round trip through the entry" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    const id = fake.entry_at(0).id;

    try fake.control_set_mute(&id, true);
    try testing.expect(try fake.control_is_muted(&id));

    try fake.control_set_volume(&id, 0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.25), try fake.control_get_volume(&id), 0.001);
}

test "a level outside the interface bounds is clamped on the way in" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    const id = fake.entry_at(0).id;

    try fake.control_set_volume(&id, 4.0);

    try testing.expectApproxEqAbs(
        interface.volume_fraction_max,
        try fake.control_get_volume(&id),
        0.001,
    );

    try fake.control_set_volume(&id, -1.0);

    try testing.expectApproxEqAbs(
        interface.volume_fraction_min,
        try fake.control_get_volume(&id),
        0.001,
    );
}

test "a scripted failure surfaces before the entry is touched" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    const id = fake.entry_at(0).id;

    fake.fault.arm(.control_is_muted);

    try testing.expectError(error.CallFailed, fake.control_is_muted(&id));
    try testing.expect(!try fake.control_is_muted(&id));
}

test "one subscriber at a time, and unsubscribe clears it" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    var witness = Witness{};

    try fake.events_subscribe(Witness.observe, &witness);

    try testing.expect(fake.events_is_subscribed());

    fake.emit(.added, .render);

    try testing.expectEqual(@as(u32, 1), witness.seen);

    fake.events_unsubscribe();

    try testing.expect(!fake.events_is_subscribed());
}

test "a scripted failure leaves no subscriber behind" {
    var fake: Fake = undefined;

    try fake.init(.{});
    defer fake.deinit();

    fake.fault.arm(.events_subscribe);

    var witness = Witness{};

    try testing.expectError(error.CallFailed, fake.events_subscribe(Witness.observe, &witness));
    try testing.expect(!fake.events_is_subscribed());
}

const Witness = struct {
    seen: u32 = 0,

    fn observe(context: *anyopaque, event: Device.Event, _: ?Direction) void {
        assert(event.is_valid());

        const witness: *Witness = @ptrCast(@alignCast(context));

        witness.seen += 1;
    }
};
