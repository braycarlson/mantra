const std = @import("std");

const device_module = @import("device.zig");
const Linux = @import("platform/linux.zig");
const pulse = @import("platform/linux/pulse.zig");
const stream_module = @import("stream.zig");
const sys = @import("platform/linux/sys.zig");

const assert = std.debug.assert;
const linux = std.os.linux;
const testing = std.testing;

const Device = device_module.Device;
const Direction = device_module.Direction;
const Module = stream_module.Module;
const Owner = stream_module.Owner;
const Stream = stream_module.Stream;

const Pair = struct {
    input: Stream.Handle,
    output: Stream.Handle,
};

const Probe = struct {
    listed_ns: u64,
    module: Module,
    monitor: []const u8,
    sink: []const u8,
};

const Names = struct {
    arguments: [arguments_bytes_max]u8,
    monitor: [name_bytes_max]u8,
    sink: [name_bytes_max]u8,
};

const Exchange = struct {
    count: u32,
    latency_ns: i96,
    onset: u32,
};

const Remap = struct {
    listed_ns: u64,
    module: Module,
    source: []const u8,
};

const RemapNames = struct {
    arguments: [arguments_bytes_max]u8,
    source: [name_bytes_max]u8,
};

const Watch = struct {
    base: std.Io.Timestamp,
    counts: [2]std.atomic.Value(u32),
    times_ns: [2]std.atomic.Value(u64),

    fn init(watch: *Watch) void {
        watch.base = std.Io.Clock.awake.now(testing.io);
        watch.counts = .{ .init(0), .init(0) };
        watch.times_ns = .{ .init(0), .init(0) };

        assert(watch.count(.capture) == 0);
        assert(watch.count(.render) == 0);
    }

    fn observe(context: *anyopaque, event: Device.Event, direction: ?Direction) void {
        assert(event.is_valid());

        if (event != .state_changed) return;

        const watch: *Watch = @ptrCast(@alignCast(context));
        const value = direction orelse return;
        const slot = @backingInt(value);

        watch.times_ns[slot].store(watch.elapsed_ns(), .seq_cst);
        _ = watch.counts[slot].fetchAdd(1, .seq_cst);
    }

    fn elapsed_ns(watch: *const Watch) u64 {
        const now = std.Io.Clock.awake.now(testing.io);
        const result: u64 = @intCast(watch.base.durationTo(now).nanoseconds);

        assert(result < std.time.ns_per_hour);

        return result;
    }

    fn count(watch: *const Watch, direction: Direction) u32 {
        assert(direction.is_valid());

        return watch.counts[@backingInt(direction)].load(.seq_cst);
    }

    fn time_ns(watch: *const Watch, direction: Direction) u64 {
        assert(direction.is_valid());

        return watch.times_ns[@backingInt(direction)].load(.seq_cst);
    }
};

const Flow = struct {
    input: ?Stream.Handle = null,
    output: ?Stream.Handle = null,

    fn open(flow: *Flow, backend: *Linux, direction: Direction, device: []const u8) !void {
        assert(device.len > 0);

        const handle_slot = flow.handle_of(direction);

        if (handle_slot.* != null) return error.StreamOpen;

        handle_slot.* = try backend.streams_open(&.{
            .channels = 1,
            .device = device,
            .direction = direction,
            .name = "mantra state probe",
        });

        assert(flow.handle_of(direction).* != null);
    }

    fn close(flow: *Flow, backend: *Linux, direction: Direction) !void {
        const handle_slot = flow.handle_of(direction);
        const handle = handle_slot.* orelse return error.StreamMissing;

        handle_slot.* = null;

        try backend.streams_close(handle);

        assert(flow.handle_of(direction).* == null);
    }

    fn close_all(flow: *Flow, backend: *Linux) void {
        if (flow.input) |handle| backend.streams_close(handle) catch |err| {
            std.debug.print("could not close the state probe input: {t}\n", .{err});
        };

        if (flow.output) |handle| backend.streams_close(handle) catch |err| {
            std.debug.print("could not close the state probe output: {t}\n", .{err});
        };

        flow.* = .{};
    }

    fn handle_of(flow: *Flow, direction: Direction) *?Stream.Handle {
        assert(direction.is_valid());

        const result = switch (direction) {
            .capture => &flow.input,
            .render => &flow.output,
        };

        return result;
    }
};

const Awaited = struct {
    baseline: u32,
    id: *const Device.Id,
    running: bool,
    start_ns: u64,
};

const Transition = struct {
    events: u32,
    latency_ns: u64,
    server: Device.State,
};

const Visit = struct {
    joined: Transition,
    left: Transition,
};

const Rig = struct {
    application: *Linux,
    application_flow: Flow,
    denoiser: *Linux,
    denoiser_flow: Flow,
    watch: *const Watch,
};

const Probes = struct {
    hardware_monitor: []const u8,
    hardware_sink: []const u8,
    microphone: Device.Id,
    microphone_name: []const u8,
    speaker: Device.Id,
    speaker_monitor: []const u8,
    speaker_name: []const u8,
};

const amplitude: f32 = 0.5;
const arguments_bytes_max: u32 = 256;
const cycles_max: u32 = 5;
const frequency: f32 = 1000;
const idle_duration_ns: i96 = 2 * std.time.ns_per_s;
const idle_rounds_max: u32 = 4096;
const idle_wait_ms: i32 = 50;
const listed_attempts_max: u32 = 2000;
const name_bytes_max: u32 = 96;
const onset_level: f32 = 0.01;
const recorded_samples_max: u32 = stream_module.sample_rate;
const rounds_max: u32 = 800;
const settle_rounds: u32 = 30;
const settle_samples: u32 = 960;
const transition_rounds_max: u32 = 1024;
const transition_timeout_ns: u64 = 2 * std.time.ns_per_s;
const wait_ms: i32 = 10;
const window_samples: u32 = 4800;

comptime {
    assert(settle_samples + window_samples < recorded_samples_max);
    assert(amplitude < 1);
    assert(rounds_max * @as(u32, @intCast(wait_ms)) >= 2000);
}

fn backend_open() !*Linux {
    const backend = try testing.allocator.create(Linux);

    backend.init(.{}) catch |err| {
        testing.allocator.destroy(backend);

        return switch (err) {
            error.ServiceUnavailable => error.SkipZigTest,
            else => err,
        };
    };

    assert(backend.connection.is_open());

    return backend;
}

fn backend_close(backend: *Linux) void {
    assert(backend.connection.is_open());

    backend.deinit();
    testing.allocator.destroy(backend);
}

fn probe_load(backend: *Linux, names: *Names) !Probe {
    assert(backend.connection.is_open());

    var random: [8]u8 = undefined;

    testing.io.random(&random);

    const tag = std.mem.readInt(u64, &random, .little);
    const sink = try std.mem.print(&names.sink, "mantra_probe_{d}_{x}", .{ linux.getpid(), tag });
    const monitor = try std.mem.print(&names.monitor, "{s}.monitor", .{sink});

    const arguments = try std.mem.print(
        &names.arguments,
        "sink_name={s} sink_properties=device.description={s}",
        .{ sink, sink },
    );

    const module = try backend.modules_load("module-null-sink", arguments);
    errdefer module_unload(backend, module, sink);

    const sink_listed_ns = try listed_await(backend, &try Device.Id.init(.render, sink));
    const monitor_listed_ns = try listed_await(backend, &try Device.Id.init(.capture, monitor));
    const sink_owner = try backend.modules_owner(&try Device.Id.init(.render, sink));
    const monitor_owner = try backend.modules_owner(&try Device.Id.init(.capture, monitor));

    try testing.expectEqual(Owner{ .module = module }, sink_owner);
    try testing.expectEqual(Owner{ .module = module }, monitor_owner);

    return .{
        .listed_ns = sink_listed_ns + monitor_listed_ns,
        .module = module,
        .monitor = monitor,
        .sink = sink,
    };
}

fn listed_await(backend: *Linux, id: *const Device.Id) !u64 {
    assert(id.is_valid());

    const start = std.Io.Clock.awake.now(testing.io);
    var attempt: u32 = 0;

    while (attempt < listed_attempts_max) : (attempt += 1) {
        if (backend.control_get_state(id)) |_| {
            const now = std.Io.Clock.awake.now(testing.io);
            const result: u64 = @intCast(start.durationTo(now).nanoseconds);

            assert(result < std.time.ns_per_hour);

            return result;
        } else |err| switch (err) {
            error.DeviceUnknown => {},
            else => return err,
        }

        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }

    return error.DeviceMissing;
}

fn module_unload(backend: *Linux, module: Module, name: []const u8) void {
    assert(@backingInt(module) != pulse.index_invalid);
    assert(name.len > 0);

    backend.modules_unload(module) catch |err| {
        std.debug.print("could not unload the probe module of {s}: {t}\n", .{ name, err });
    };
}

fn probe_unload(backend: *Linux, probe: *const Probe) void {
    assert(probe.sink.len > 0);

    module_unload(backend, probe.module, probe.sink);
}

fn remap_load(backend: *Linux, probe: *const Probe, names: *RemapNames) !Remap {
    assert(probe.monitor.len > probe.sink.len);

    const source = try std.mem.print(&names.source, "{s}_mic", .{probe.sink});

    const arguments = try std.mem.print(
        &names.arguments,
        "source_name={s} master={s} source_properties=device.description={s}",
        .{ source, probe.monitor, source },
    );

    const module = try backend.modules_load("module-remap-source", arguments);
    errdefer module_unload(backend, module, source);

    const listed_ns = try listed_await(backend, &try Device.Id.init(.capture, source));

    return .{ .listed_ns = listed_ns, .module = module, .source = source };
}

fn remap_unload(backend: *Linux, remap: *const Remap) void {
    assert(remap.source.len > 0);

    module_unload(backend, remap.module, remap.source);
}

fn pair_open(backend: *Linux, probe: *const Probe) !Pair {
    assert(probe.monitor.len > probe.sink.len);

    const output = try backend.streams_open(&.{
        .channels = 1,
        .device = probe.sink,
        .direction = .render,
        .name = "mantra probe output",
    });

    errdefer backend.streams_close(output) catch |err| {
        std.debug.print("could not close the probe output: {t}\n", .{err});
    };

    const input = try backend.streams_open(&.{
        .channels = 1,
        .device = probe.monitor,
        .direction = .capture,
        .name = "mantra probe input",
    });

    return .{ .input = input, .output = output };
}

fn pair_close(backend: *Linux, pair: Pair) void {
    assert(@backingInt(pair.input) != @backingInt(pair.output));

    backend.streams_close(pair.input) catch |err| {
        std.debug.print("could not close the probe input: {t}\n", .{err});
    };

    backend.streams_close(pair.output) catch |err| {
        std.debug.print("could not close the probe output: {t}\n", .{err});
    };
}

fn is_resting(state: Device.State) bool {
    assert(state.is_valid());

    const result = switch (state) {
        .idle, .suspended => true,
        .running, .unknown => false,
    };

    return result;
}

fn flow_service(backend: *Linux, flow: *const Flow, wait: i32) !void {
    assert(wait >= 0);

    const descriptor = backend.streams_descriptor() orelse {
        if (wait > 0) try testing.io.sleep(.fromMilliseconds(wait), .awake);

        return;
    };

    _ = try sys.readable(descriptor, wait);
    try backend.streams_pump();

    if (flow.input) |input| {
        var drained: [stream_module.ring_samples]f32 = undefined;

        _ = backend.streams_read(input, &drained);
    }

    if (flow.output) |output| {
        const silence: [4 * stream_module.fragment_frames]f32 = @splat(0);
        const wanted = @min(silence.len, backend.streams_status(output).requested);

        _ = try backend.streams_write(output, silence[0..wanted]);
    }
}

fn rig_service(rig: *const Rig, rounds: u32) !void {
    assert(rounds > 0);

    var round: u32 = 0;

    while (round < rounds) : (round += 1) {
        try flow_service(rig.denoiser, &rig.denoiser_flow, wait_ms);
        try flow_service(rig.application, &rig.application_flow, 0);
    }
}

fn server_state(backend: *Linux, id: *const Device.Id) !Device.State {
    assert(id.is_valid());

    const command: pulse.Command = switch (id.direction) {
        .capture => .get_source_info_list,
        .render => .get_sink_info_list,
    };

    var raw = pulse.DeviceList{};

    backend.connection.list(command, &raw) catch |err| switch (err) {
        error.Exhausted => {},
        else => return err,
    };

    const device = raw.find(id.slice()) orelse return error.DeviceMissing;
    return device.state;
}

fn await_state(rig: *const Rig, awaited: Awaited) !Transition {
    assert(awaited.id.is_valid());

    const direction = awaited.id.direction;
    var seen = awaited.baseline;
    var round: u32 = 0;

    while (round < transition_rounds_max) : (round += 1) {
        try rig_service(rig, 1);

        if (rig.watch.elapsed_ns() - awaited.start_ns > transition_timeout_ns) break;

        const count = rig.watch.count(direction);

        if (count == seen) continue;

        seen = count;

        const state = try rig.denoiser.control_get_state(awaited.id);

        if ((state == .running) != awaited.running) continue;

        return .{
            .events = count - awaited.baseline,
            .latency_ns = rig.watch.time_ns(direction) -| awaited.start_ns,
            .server = try server_state(rig.denoiser, awaited.id),
        };
    }

    const state = try rig.denoiser.control_get_state(awaited.id);
    const server = try server_state(rig.denoiser, awaited.id);

    std.debug.print("{s} stayed {t}, the server reporting {t}, without the transition\n", .{
        awaited.id.slice(),
        state,
        server,
    });

    return error.TransitionMissing;
}

fn microphone_visit(rig: *Rig, probes: *const Probes) !Visit {
    assert(probes.microphone.direction == .capture);

    var result: Visit = undefined;

    var awaited: Awaited = .{
        .baseline = rig.watch.count(.capture),
        .id = &probes.microphone,
        .running = true,
        .start_ns = rig.watch.elapsed_ns(),
    };

    try rig.application_flow.open(rig.application, .capture, probes.microphone_name);
    result.joined = try await_state(rig, awaited);

    try rig.denoiser_flow.open(rig.denoiser, .capture, probes.hardware_monitor);
    try rig.denoiser_flow.open(rig.denoiser, .render, probes.speaker_name);
    try rig_service(rig, settle_rounds);

    awaited.baseline = rig.watch.count(.capture);
    awaited.running = false;
    awaited.start_ns = rig.watch.elapsed_ns();

    try rig.application_flow.close(rig.application, .capture);
    result.left = try await_state(rig, awaited);

    try rig.denoiser_flow.close(rig.denoiser, .render);
    try rig.denoiser_flow.close(rig.denoiser, .capture);

    return result;
}

fn speaker_visit(rig: *Rig, probes: *const Probes) !Visit {
    assert(probes.speaker.direction == .render);

    var result: Visit = undefined;

    var awaited: Awaited = .{
        .baseline = rig.watch.count(.render),
        .id = &probes.speaker,
        .running = true,
        .start_ns = rig.watch.elapsed_ns(),
    };

    try rig.application_flow.open(rig.application, .render, probes.speaker_name);
    result.joined = try await_state(rig, awaited);

    try rig.denoiser_flow.open(rig.denoiser, .capture, probes.speaker_monitor);
    try rig.denoiser_flow.open(rig.denoiser, .render, probes.hardware_sink);
    try rig_service(rig, settle_rounds);

    awaited.baseline = rig.watch.count(.render);
    awaited.running = false;
    awaited.start_ns = rig.watch.elapsed_ns();

    try rig.application_flow.close(rig.application, .render);
    result.left = try await_state(rig, awaited);

    try rig.denoiser_flow.close(rig.denoiser, .render);
    try rig.denoiser_flow.close(rig.denoiser, .capture);

    return result;
}

fn visits_report(cycle: u32, microphone: *const Visit, speakers: *const Visit) void {
    assert(cycle < cycles_max);

    std.debug.print(
        "cycle {d}: microphone running {d:.1} ms, idle {d:.1} ms with the server at {t}; " ++
            "speaker running {d:.1} ms, idle {d:.1} ms with the server at {t}\n",
        .{
            cycle,
            milliseconds(microphone.joined),
            milliseconds(microphone.left),
            microphone.left.server,
            milliseconds(speakers.joined),
            milliseconds(speakers.left),
            speakers.left.server,
        },
    );
}

fn milliseconds(transition: Transition) f64 {
    assert(transition.events > 0);

    const nanoseconds: f64 = @floatFromInt(transition.latency_ns);
    const result = nanoseconds / std.time.ns_per_ms;

    assert(result <= nanoseconds);

    return result;
}

fn sine(index: u64) f32 {
    assert(index < 1 << 48);

    const rate: f32 = @floatFromInt(stream_module.sample_rate);
    const step: f32 = @floatFromInt(index % stream_module.sample_rate);
    const result = amplitude * @sin(2 * std.math.pi * frequency * step / rate);

    assert(@abs(result) <= amplitude);

    return result;
}

fn exchange(backend: *Linux, pair: Pair, recorded: []f32) !Exchange {
    assert(@backingInt(pair.input) != @backingInt(pair.output));
    assert(recorded.len == recorded_samples_max);

    const descriptor = backend.streams_descriptor() orelse return error.DescriptorMissing;
    var block: [stream_module.fragment_frames]f32 = undefined;
    var generated: u64 = 0;
    var result: Exchange = .{ .count = 0, .latency_ns = 0, .onset = 0 };
    var started: ?std.Io.Timestamp = null;
    var arrived = false;
    var round: u32 = 0;

    while (round < rounds_max) : (round += 1) {
        _ = try sys.readable(descriptor, wait_ms);
        try backend.streams_pump();

        const wanted = @min(block.len, backend.streams_status(pair.output).requested);

        for (block[0..wanted], 0..) |*sample, offset| {
            sample.* = sine(generated + offset);
        }

        const written = try backend.streams_write(pair.output, block[0..wanted]);

        if (started == null) {
            if (written > 0) started = std.Io.Clock.awake.now(testing.io);
        }

        generated += written;

        const got = backend.streams_read(pair.input, recorded[result.count..]);

        if (!arrived) {
            for (recorded[result.count..][0..got], result.count..) |sample, index| {
                if (@abs(sample) < onset_level) continue;

                const start = started orelse return error.SineEarly;
                const now = std.Io.Clock.awake.now(testing.io);

                arrived = true;
                result.onset = @intCast(index);
                result.latency_ns = start.durationTo(now).nanoseconds;

                break;
            }
        }

        result.count += got;

        const needed = result.onset + settle_samples + window_samples;

        if (arrived) {
            if (result.count >= needed) return result;
        }

        if (result.count == recorded.len) return error.RecordingFull;
    }

    return error.SineMissing;
}

const Fit = struct {
    amplitude: f32,
    correlation: f32,
};

fn fit(window: []const f32) Fit {
    assert(window.len == window_samples);

    var sine_sum: f64 = 0;
    var cosine_sum: f64 = 0;
    var energy: f64 = 0;
    const rate: f64 = @floatFromInt(stream_module.sample_rate);

    for (window, 0..) |sample, index| {
        const step: f64 = @floatFromInt(index);
        const angle = 2 * std.math.pi * @as(f64, frequency) * step / rate;
        const value: f64 = sample;

        sine_sum += value * @sin(angle);
        cosine_sum += value * @cos(angle);
        energy += value * value;
    }

    const count: f64 = @floatFromInt(window.len);
    const projected = sine_sum * sine_sum + cosine_sum * cosine_sum;

    const result: Fit = .{
        .amplitude = @floatCast(2 * @sqrt(projected) / count),
        .correlation = @floatCast(projected / (energy * count / 2)),
    };

    assert(result.amplitude >= 0);

    return result;
}

fn cpu_time_ns() i64 {
    var usage: linux.rusage = undefined;

    assert(linux.errno(linux.getrusage(linux.rusage.SELF, &usage)) == .SUCCESS);

    const user = usage.utime.sec * std.time.ns_per_s + usage.utime.usec * std.time.ns_per_us;
    const system = usage.stime.sec * std.time.ns_per_s + usage.stime.usec * std.time.ns_per_us;
    const result: i64 = @intCast(user + system);

    assert(result >= 0);

    return result;
}

test "a sine played into a null sink returns on its monitor" {
    const backend = try backend_open();
    defer backend_close(backend);

    var names: Names = undefined;
    const probe = try probe_load(backend, &names);
    defer probe_unload(backend, &probe);

    const pair = try pair_open(backend, &probe);
    defer pair_close(backend, pair);

    const recorded = try testing.allocator.alloc(f32, recorded_samples_max);
    defer testing.allocator.free(recorded);

    const result = try exchange(backend, pair, recorded);
    const window = recorded[result.onset + settle_samples ..][0..window_samples];
    const measured = fit(window);
    const latency_ms = @as(f64, @floatFromInt(result.latency_ns)) / std.time.ns_per_ms;

    std.debug.print(
        "round trip {d:.1} ms, correlation {d:.4}, amplitude {d:.4}\n",
        .{ latency_ms, measured.correlation, measured.amplitude },
    );

    try testing.expect(measured.correlation > 0.99);
    try testing.expect(@abs(measured.amplitude - amplitude) < 0.05);
}

test "an idle stream pair costs little processor time" {
    const backend = try backend_open();
    defer backend_close(backend);

    var names: Names = undefined;
    const probe = try probe_load(backend, &names);
    defer probe_unload(backend, &probe);

    const pair = try pair_open(backend, &probe);
    defer pair_close(backend, pair);

    const descriptor = backend.streams_descriptor() orelse return error.DescriptorMissing;
    var drained: [stream_module.ring_samples]f32 = undefined;
    const cpu_start = cpu_time_ns();
    const wall_start = std.Io.Clock.awake.now(testing.io);
    var round: u32 = 0;
    var wall_ns: i96 = 0;

    while (round < idle_rounds_max) : (round += 1) {
        _ = try sys.readable(descriptor, idle_wait_ms);
        try backend.streams_pump();

        _ = backend.streams_read(pair.input, &drained);

        wall_ns = wall_start.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds;

        if (wall_ns >= idle_duration_ns) break;
    }

    try testing.expect(wall_ns >= idle_duration_ns);

    const cpu_ns = cpu_time_ns() - cpu_start;
    const share = @as(f64, @floatFromInt(cpu_ns)) / @as(f64, @floatFromInt(wall_ns));
    const wall_ms = @divTrunc(wall_ns, std.time.ns_per_ms);

    std.debug.print("idle pair: {d:.3}% of one core over {d} ms\n", .{ share * 100, wall_ms });

    try testing.expect(share < 0.05);
}

test "a module the server does not have is refused" {
    const backend = try backend_open();
    defer backend_close(backend);

    const missing = backend.modules_load("module-mantra-missing", "");

    try testing.expectError(error.ModuleRefused, missing);
}

test "unloading a module index the server never issued is refused" {
    const backend = try backend_open();
    defer backend_close(backend);

    const stale: Module = @fromBackingInt(0x7ffffff0);

    try testing.expectError(error.ModuleRefused, backend.modules_unload(stale));
}

test "a stream to a sink the server does not have is unknown" {
    const backend = try backend_open();
    defer backend_close(backend);

    const options: Stream.Options = .{
        .channels = 2,
        .device = "mantra_sink_that_does_not_exist",
        .direction = .render,
        .name = "mantra probe",
    };

    try testing.expectError(error.DeviceUnknown, backend.streams_open(&options));
    try testing.expect(backend.streams_descriptor() == null);
}

test "an application leaving a virtual device is seen through the events while mantra streams" {
    const denoiser = try backend_open();
    defer backend_close(denoiser);

    const application = try backend_open();
    defer backend_close(application);

    var watch: Watch = undefined;

    watch.init();

    try denoiser.events_subscribe(Watch.observe, &watch);
    defer denoiser.events_unsubscribe();

    var speaker_names: Names = undefined;
    const speaker = try probe_load(denoiser, &speaker_names);
    defer probe_unload(denoiser, &speaker);

    var hardware_names: Names = undefined;
    const hardware = try probe_load(denoiser, &hardware_names);
    defer probe_unload(denoiser, &hardware);

    var remap_names: RemapNames = undefined;
    const remap = try remap_load(denoiser, &speaker, &remap_names);
    defer remap_unload(denoiser, &remap);

    const probes: Probes = .{
        .hardware_monitor = hardware.monitor,
        .hardware_sink = hardware.sink,
        .microphone = try Device.Id.init(.capture, remap.source),
        .microphone_name = remap.source,
        .speaker = try Device.Id.init(.render, speaker.sink),
        .speaker_monitor = speaker.monitor,
        .speaker_name = speaker.sink,
    };

    const listed_ms = @as(f64, @floatFromInt(remap.listed_ns)) / std.time.ns_per_ms;

    std.debug.print("the remap source was listed {d:.1} ms after it loaded\n", .{listed_ms});

    try testing.expect(is_resting(try denoiser.control_get_state(&probes.microphone)));
    try testing.expect(is_resting(try denoiser.control_get_state(&probes.speaker)));

    var rig: Rig = .{
        .application = application,
        .application_flow = .{},
        .denoiser = denoiser,
        .denoiser_flow = .{},
        .watch = &watch,
    };

    defer rig.application_flow.close_all(application);
    defer rig.denoiser_flow.close_all(denoiser);

    var cycle: u32 = 0;

    while (cycle < cycles_max) : (cycle += 1) {
        const microphone = try microphone_visit(&rig, &probes);
        const speakers = try speaker_visit(&rig, &probes);

        visits_report(cycle, &microphone, &speakers);
    }

    try testing.expect(is_resting(try denoiser.control_get_state(&probes.microphone)));
    try testing.expect(is_resting(try denoiser.control_get_state(&probes.speaker)));
}
