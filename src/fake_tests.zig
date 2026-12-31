const std = @import("std");

const mantra = @import("mantra.zig");

const Device = mantra.Device;
const Direction = mantra.Direction;
const Mixer = mantra.MixerType(mantra.Fake);
const assert = std.debug.assert;
const testing = std.testing;

test {
    _ = @import("mixer.zig");
    _ = @import("platform/fake.zig");
    _ = @import("mantra.zig");
}

const Recorder = struct {
    count: u32 = 0,
    directions: [8]?Direction = @splat(null),
    events: [8]Device.Event = @splat(.added),

    fn on_change(recorder: *Recorder, event: Device.Event, direction: ?Direction) void {
        if (recorder.count == recorder.events.len) return;

        recorder.events[recorder.count] = event;
        recorder.directions[recorder.count] = direction;
        recorder.count += 1;
    }
};

fn first(mixer: *Mixer, direction: Direction) !Device.Id {
    var list = Device.List.init();

    try mixer.enumerate(&list, direction);
    try testing.expect(!list.is_empty());

    return list.slice()[0].id;
}

test "enumeration returns only the devices of the requested direction" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    var capture = Device.List.init();
    var render = Device.List.init();

    try mixer.enumerate(&capture, .capture);
    try mixer.enumerate(&render, .render);

    try testing.expectEqual(@as(u32, 2), capture.count);
    try testing.expectEqual(@as(u32, 2), render.count);

    for (capture.slice()) |device| {
        try testing.expectEqual(Direction.capture, device.id.direction);
    }

    for (render.slice()) |device| {
        try testing.expectEqual(Direction.render, device.id.direction);
    }

    try testing.expectEqualStrings("Fake Speakers", render.slice()[0].get_name());
}

test "enumeration marks exactly the default device of each direction" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    var list = Device.List.init();

    try mixer.enumerate(&list, .render);

    try testing.expect(list.slice()[0].is_default);
    try testing.expect(!list.slice()[1].is_default);

    const id = try mixer.default(.render);

    try testing.expect(id.eql(&list.slice()[0].id));
}

test "setting the default moves it and enumeration agrees" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    var list = Device.List.init();

    try mixer.enumerate(&list, .capture);

    const second = list.slice()[1].id;

    try mixer.set_default(&second);

    const id = try mixer.default(.capture);

    try testing.expect(id.eql(&second));

    try mixer.enumerate(&list, .capture);

    try testing.expect(!list.slice()[0].is_default);
    try testing.expect(list.slice()[1].is_default);
}

test "mute state round trips through the control surface" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const id = try first(&mixer, .capture);

    try testing.expect(!try mixer.is_muted(&id));

    try mixer.mute(&id);

    try testing.expect(try mixer.is_muted(&id));

    try mixer.unmute(&id);

    try testing.expect(!try mixer.is_muted(&id));
}

test "a subscriber receives injected events and unsubscribes cleanly" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    var recorder = Recorder{};

    try mixer.subscribe(Recorder, &recorder, Recorder.on_change);

    mixer.platform.emit(.added, null);
    mixer.platform.emit(.default_changed, .render);

    try testing.expectEqual(@as(u32, 2), recorder.count);
    try testing.expectEqual(Device.Event.added, recorder.events[0]);
    try testing.expectEqual(Device.Event.default_changed, recorder.events[1]);

    mixer.unsubscribe();

    mixer.platform.emit(.removed, null);

    try testing.expectEqual(@as(u32, 2), recorder.count);
}

test "a subscription can be renewed after it is released" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    var recorder = Recorder{};

    try mixer.subscribe(Recorder, &recorder, Recorder.on_change);

    mixer.unsubscribe();

    try mixer.subscribe(Recorder, &recorder, Recorder.on_change);

    mixer.platform.emit(.state_changed, .capture);

    try testing.expectEqual(@as(u32, 1), recorder.count);
    try testing.expect(mixer.is_subscribed());
}

test "removing a device clears the default that pointed at it" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const id = try mixer.default(.capture);

    mixer.platform.remove(&id);

    try testing.expectError(error.DefaultMissing, mixer.default(.capture));

    var list = Device.List.init();

    try mixer.enumerate(&list, .capture);

    try testing.expectEqual(@as(u32, 1), list.count);
}

test "injected failures surface as errors and clear themselves" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const id = try first(&mixer, .capture);

    mixer.platform.fault.arm(.control_set_mute);

    try testing.expectError(error.CallFailed, mixer.mute(&id));

    try mixer.mute(&id);

    try testing.expect(try mixer.is_muted(&id));
}

test "every call reaching the backend is recorded" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const id = try first(&mixer, .capture);
    const before = mixer.platform.count_of(.control_set_mute);

    try mixer.mute(&id);
    try mixer.unmute(&id);

    try testing.expectEqual(before + 2, mixer.platform.count_of(.control_set_mute));
    try testing.expectEqual(@as(u32, 1), mixer.platform.count_of(.init));
}

const Stream = mantra.Stream;

fn contains(mixer: *Mixer, direction: Direction, name: []const u8) !bool {
    assert(name.len > 0);

    var list = Device.List.init();
    const id = try Device.Id.init(direction, name);

    try mixer.enumerate(&list, direction);

    return list.find(&id) != null;
}

fn options_of(direction: Direction, device: []const u8) Stream.Options {
    assert(device.len <= mantra.limits.id_bytes_max);

    return .{ .channels = 1, .device = device, .direction = direction, .name = "Probe" };
}

test "a null sink appears as a render device and a monitor until it is unloaded" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const module = try mixer.load_module("module-null-sink", "sink_name=virtual rate=48000");

    try testing.expect(try contains(&mixer, .render, "virtual"));
    try testing.expect(try contains(&mixer, .capture, "virtual.monitor"));

    try mixer.unload_module(module);

    try testing.expect(!try contains(&mixer, .render, "virtual"));
    try testing.expect(!try contains(&mixer, .capture, "virtual.monitor"));
}

test "a module the server cannot load is refused" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    try testing.expectError(error.ModuleRefused, mixer.load_module("module-missing", ""));
    const nameless = mixer.load_module("module-null-sink", "rate=48000");

    try testing.expectError(error.ModuleRefused, nameless);

    const orphan = "source_name=orphan master=absent.monitor";

    try testing.expectError(error.ModuleRefused, mixer.load_module("module-remap-source", orphan));
}

test "samples written to a null sink arrive on its monitor and on a remap of it" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const sink = try mixer.load_module("module-null-sink", "sink_name=virtual");
    const remap_arguments = "source_name=mic master=virtual.monitor";
    const remap = try mixer.load_module("module-remap-source", remap_arguments);
    const output = try mixer.open_stream(&options_of(.render, "virtual"));
    const monitor = try mixer.open_stream(&options_of(.capture, "virtual.monitor"));
    const microphone = try mixer.open_stream(&options_of(.capture, "mic"));
    const samples = [_]f32{ 0.25, -0.5, 0.75, -1.0 };

    try testing.expectEqual(@as(u32, 4), try mixer.write_stream(output, &samples));

    var received: [8]f32 = undefined;

    try testing.expectEqual(@as(u32, 4), mixer.read_stream(monitor, &received));
    try testing.expectEqualSlices(f32, &samples, received[0..4]);
    try testing.expectEqual(@as(u32, 4), mixer.read_stream(microphone, &received));
    try testing.expectEqualSlices(f32, &samples, received[0..4]);
    try testing.expectEqual(@as(u32, 0), mixer.read_stream(monitor, &received));

    try mixer.close_stream(microphone);
    try mixer.close_stream(monitor);
    try mixer.close_stream(output);
    try mixer.unload_module(remap);
    try mixer.unload_module(sink);
}

fn owner_of(mixer: *Mixer, direction: Direction, name: []const u8) !mantra.Owner {
    assert(name.len > 0);
    assert(direction.is_valid());

    const id = try Device.Id.init(direction, name);

    return try mixer.get_owner(&id);
}

test "a device names the module that created it, and a device no module made names none" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const sink = try mixer.load_module("module-null-sink", "sink_name=virtual");
    const remap_arguments = "source_name=mic master=virtual.monitor";
    const remap = try mixer.load_module("module-remap-source", remap_arguments);

    try testing.expect(sink != remap);

    try testing.expectEqual(
        mantra.Owner{ .module = sink },
        try owner_of(&mixer, .render, "virtual"),
    );

    try testing.expectEqual(
        mantra.Owner{ .module = sink },
        try owner_of(&mixer, .capture, "virtual.monitor"),
    );

    try testing.expectEqual(mantra.Owner{ .module = remap }, try owner_of(&mixer, .capture, "mic"));

    try testing.expectEqual(
        mantra.Owner.none,
        try owner_of(&mixer, .render, "fake-render-0"),
    );

    try testing.expectError(error.DeviceUnknown, owner_of(&mixer, .render, "mic"));

    mixer.platform.fault.arm(.modules_owner);

    try testing.expectError(error.CallFailed, owner_of(&mixer, .render, "virtual"));

    try mixer.unload_module(remap);
    try mixer.unload_module(sink);
    try testing.expectError(error.DeviceUnknown, owner_of(&mixer, .render, "virtual"));
    try testing.expectEqual(@as(u32, 7), mixer.platform.count_of(.modules_owner));
}

test "a render stream accepts only what the server requested until the next pump" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const output = try mixer.open_stream(&options_of(.render, ""));
    const credit = mixer.get_stream_status(output).requested;
    const block: [mantra.Fake.request_samples + 16]f32 = @splat(0.125);

    try testing.expect(credit > 0);
    try testing.expectEqual(credit, try mixer.write_stream(output, &block));
    try testing.expectEqual(@as(u32, 0), mixer.get_stream_status(output).requested);
    try testing.expectEqual(@as(u32, 0), try mixer.write_stream(output, &block));

    try mixer.pump_streams();

    try testing.expectEqual(credit, mixer.get_stream_status(output).requested);

    try mixer.close_stream(output);
}

test "unloading a sink kills the streams that used it" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const sink = try mixer.load_module("module-null-sink", "sink_name=virtual");
    const output = try mixer.open_stream(&options_of(.render, "virtual"));

    try mixer.unload_module(sink);

    const samples = [_]f32{ 0.5, 0.5 };

    try testing.expect(mixer.get_stream_status(output).killed);
    try testing.expectEqual(@as(u32, 0), try mixer.write_stream(output, &samples));

    try mixer.close_stream(output);
}

test "streams are bounded and name only devices the server has" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const absent = mixer.open_stream(&options_of(.capture, "absent"));

    try testing.expectError(error.DeviceUnknown, absent);

    var handles: [mantra.limits.stream_count_max]Stream.Handle = undefined;

    for (&handles) |*handle| {
        handle.* = try mixer.open_stream(&options_of(.capture, ""));
    }

    const overflow = mixer.open_stream(&options_of(.capture, ""));

    try testing.expectError(error.StreamsExhausted, overflow);

    for (handles) |handle| {
        try mixer.close_stream(handle);
    }

    try testing.expect(mixer.get_stream_descriptor() == null);
}

test "every stream and module call fails once when its fault is armed" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    mixer.platform.fault.arm(.modules_load);

    const refused = mixer.load_module("module-null-sink", "sink_name=a");

    try testing.expectError(error.CallFailed, refused);

    const sink = try mixer.load_module("module-null-sink", "sink_name=a");

    mixer.platform.fault.arm(.streams_open);

    try testing.expectError(error.CallFailed, mixer.open_stream(&options_of(.render, "a")));

    const output = try mixer.open_stream(&options_of(.render, "a"));
    const samples = [_]f32{0.5};

    mixer.platform.fault.arm(.streams_write);

    try testing.expectError(error.CallFailed, mixer.write_stream(output, &samples));

    mixer.platform.fault.arm(.streams_pump);

    try testing.expectError(error.CallFailed, mixer.pump_streams());

    mixer.platform.fault.arm(.streams_close);

    try testing.expectError(error.CallFailed, mixer.close_stream(output));

    mixer.platform.fault.arm(.modules_unload);

    try testing.expectError(error.CallFailed, mixer.unload_module(sink));

    try mixer.unload_module(sink);
    try testing.expectEqual(@as(u32, 2), mixer.platform.count_of(.modules_load));
    try testing.expectEqual(@as(u32, 2), mixer.platform.count_of(.modules_unload));
    try testing.expectEqual(@as(u32, 1), mixer.platform.count_of(.streams_close));
}

fn state_of(mixer: *Mixer, direction: Direction, name: []const u8) !Device.State {
    assert(name.len > 0);

    const id = try Device.Id.init(direction, name);

    return try mixer.get_state(&id);
}

test "a device rests suspended and each transition reaches the subscriber once" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    var recorder = Recorder{};

    try mixer.subscribe(Recorder, &recorder, Recorder.on_change);

    const id = try first(&mixer, .capture);

    try testing.expectEqual(Device.State.suspended, try mixer.get_state(&id));

    try mixer.platform.set_state(&id, .idle);
    try mixer.platform.set_state(&id, .idle);

    try testing.expectEqual(Device.State.idle, try mixer.get_state(&id));
    try testing.expectEqual(@as(u32, 1), recorder.count);
    try testing.expectEqual(Device.Event.state_changed, recorder.events[0]);
    try testing.expectEqual(Direction.capture, recorder.directions[0].?);

    var list = Device.List.init();

    try mixer.enumerate(&list, .capture);

    const found = list.find(&id) orelse return error.DeviceMissing;

    try testing.expectEqual(Device.State.idle, found.state);
    try testing.expectEqual(Device.State.suspended, list.slice()[1].state);
}

test "a source runs while it records and a sink runs while it plays" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    var recorder = Recorder{};

    try mixer.subscribe(Recorder, &recorder, Recorder.on_change);

    const microphone = try first(&mixer, .capture);
    const speakers = try first(&mixer, .render);
    const named = try mixer.open_stream(&options_of(.capture, microphone.slice()));
    const default = try mixer.open_stream(&options_of(.capture, ""));

    try testing.expectEqual(Device.State.running, try mixer.get_state(&microphone));
    try testing.expectEqual(Device.State.suspended, try mixer.get_state(&speakers));
    try testing.expectEqual(@as(u32, 1), recorder.count);

    try mixer.close_stream(named);

    try testing.expectEqual(Device.State.running, try mixer.get_state(&microphone));
    try testing.expectEqual(@as(u32, 1), recorder.count);

    try mixer.close_stream(default);

    try testing.expectEqual(Device.State.suspended, try mixer.get_state(&microphone));
    try testing.expectEqual(@as(u32, 2), recorder.count);

    const output = try mixer.open_stream(&options_of(.render, speakers.slice()));

    try testing.expectEqual(Device.State.running, try mixer.get_state(&speakers));
    try testing.expectEqual(Direction.render, recorder.directions[2].?);

    try mixer.close_stream(output);

    try testing.expectEqual(Device.State.suspended, try mixer.get_state(&speakers));
    try testing.expectEqual(@as(u32, 4), recorder.count);
    try testing.expectEqual(Direction.render, recorder.directions[3].?);
}

test "recording a remap source runs it alone and playing into its sink runs the sink" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const sink = try mixer.load_module("module-null-sink", "sink_name=virtual");
    const remap_arguments = "source_name=mic master=virtual.monitor";
    const remap = try mixer.load_module("module-remap-source", remap_arguments);

    var recorder = Recorder{};

    try mixer.subscribe(Recorder, &recorder, Recorder.on_change);

    try testing.expectEqual(Device.State.suspended, try state_of(&mixer, .capture, "mic"));
    try testing.expectEqual(Device.State.suspended, try state_of(&mixer, .render, "virtual"));

    const application = try mixer.open_stream(&options_of(.capture, "mic"));

    try testing.expectEqual(Device.State.running, try state_of(&mixer, .capture, "mic"));
    try testing.expectEqual(Device.State.suspended, try state_of(&mixer, .render, "virtual"));

    const monitor = try state_of(&mixer, .capture, "virtual.monitor");

    try testing.expectEqual(Device.State.suspended, monitor);

    const denoised = try mixer.open_stream(&options_of(.render, "virtual"));

    try testing.expectEqual(Device.State.running, try state_of(&mixer, .render, "virtual"));
    try testing.expectEqual(Device.State.running, try state_of(&mixer, .capture, "mic"));
    try testing.expectEqual(@as(u32, 2), recorder.count);

    try mixer.close_stream(application);
    try mixer.close_stream(denoised);

    try testing.expectEqual(Device.State.suspended, try state_of(&mixer, .capture, "mic"));
    try testing.expectEqual(Device.State.suspended, try state_of(&mixer, .render, "virtual"));
    try testing.expectEqual(@as(u32, 4), recorder.count);

    try mixer.unload_module(remap);
    try mixer.unload_module(sink);
}

test "a state set from outside shows once the last stream on the device closes" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    var recorder = Recorder{};

    try mixer.subscribe(Recorder, &recorder, Recorder.on_change);

    const id = try first(&mixer, .capture);
    const input = try mixer.open_stream(&options_of(.capture, id.slice()));

    try mixer.platform.set_state(&id, .idle);

    try testing.expectEqual(Device.State.running, try mixer.get_state(&id));
    try testing.expectEqual(@as(u32, 1), recorder.count);

    try mixer.close_stream(input);

    try testing.expectEqual(Device.State.idle, try mixer.get_state(&id));
    try testing.expectEqual(@as(u32, 2), recorder.count);

    try mixer.platform.set_state(&id, .running);

    const other = try mixer.open_stream(&options_of(.capture, id.slice()));

    try mixer.close_stream(other);

    try testing.expectEqual(Device.State.running, try mixer.get_state(&id));
    try testing.expectEqual(@as(u32, 3), recorder.count);
}

test "a state read fails once when its fault is armed and names a missing device unknown" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const id = try first(&mixer, .capture);
    const absent = try Device.Id.init(.capture, "absent");

    mixer.platform.fault.arm(.control_get_state);

    try testing.expectError(error.CallFailed, mixer.get_state(&id));
    try testing.expectEqual(Device.State.suspended, try mixer.get_state(&id));
    try testing.expectError(error.DeviceUnknown, mixer.get_state(&absent));
    try testing.expectError(error.DeviceUnknown, mixer.platform.set_state(&absent, .idle));
    try testing.expectEqual(@as(u32, 3), mixer.platform.count_of(.control_get_state));
}

test "a module announces each device it adds and removes, and a killed stream nothing" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    var recorder = Recorder{};

    try mixer.subscribe(Recorder, &recorder, Recorder.on_change);

    const sink = try mixer.load_module("module-null-sink", "sink_name=virtual");

    try testing.expectEqual(@as(u32, 2), recorder.count);
    try testing.expectEqual(Device.Event.added, recorder.events[0]);
    try testing.expectEqual(Direction.render, recorder.directions[0].?);
    try testing.expectEqual(Device.Event.added, recorder.events[1]);
    try testing.expectEqual(Direction.capture, recorder.directions[1].?);

    const output = try mixer.open_stream(&options_of(.render, "virtual"));

    try testing.expectEqual(Device.Event.state_changed, recorder.events[2]);

    try mixer.unload_module(sink);
    try mixer.close_stream(output);

    try testing.expectEqual(@as(u32, 5), recorder.count);
    try testing.expectEqual(Device.Event.removed, recorder.events[3]);
    try testing.expectEqual(Direction.render, recorder.directions[3].?);
    try testing.expectEqual(Device.Event.removed, recorder.events[4]);
    try testing.expectEqual(Direction.capture, recorder.directions[4].?);
}

test "a killed stream does not run a device that returns under its name" {
    var mixer: Mixer = undefined;

    try mixer.init(.{});
    defer mixer.deinit();

    const original = try mixer.load_module("module-null-sink", "sink_name=virtual");
    const output = try mixer.open_stream(&options_of(.render, "virtual"));

    try mixer.unload_module(original);

    const returned = try mixer.load_module("module-null-sink", "sink_name=virtual");

    var recorder = Recorder{};

    try mixer.subscribe(Recorder, &recorder, Recorder.on_change);

    try testing.expect(mixer.get_stream_status(output).killed);
    try testing.expectEqual(Device.State.suspended, try state_of(&mixer, .render, "virtual"));

    try mixer.close_stream(output);

    try testing.expectEqual(Device.State.suspended, try state_of(&mixer, .render, "virtual"));
    try testing.expectEqual(@as(u32, 0), recorder.count);

    try mixer.unload_module(returned);
}
