# Usage

This page describes how to enumerate and control the audio devices.

This example prints the name and volume of each capture device, and then mutes the default device:

```zig
var mixer: mantra.Mixer = undefined;

try mixer.init(.{});
defer mixer.deinit();

var list = mantra.Device.List.init();

try mixer.enumerate(&list, .capture);

for (list.slice()) |*device| {
    const volume = try mixer.get_volume(&device.id);

    std.debug.print("{s} {d:.2}\n", .{ device.get_name(), volume });
}

const microphone = try mixer.default(.capture);

try mixer.mute(&microphone);
```

The direction is `.capture` for recording devices and `.render` for playback devices. The volume is a value from 0 to 1. Do not copy or move the mixer after `init`.

| Method | Description |
|---|---|
| `enumerate(list, direction)` | A method that enumerates the devices. |
| `default(direction)` | A method that returns the ID of the default device. |
| `set_default(id)` | A method that changes the default device. |
| `get_volume(id)` | A method that returns the volume of a device. |
| `set_volume(id, volume)` | A method that sets the volume of a device. |
| `is_muted(id)` | A method that returns true if a device is muted. |
| `mute(id)` | A method that mutes a device. |
| `unmute(id)` | A method that unmutes a device. |

## Events

`subscribe` registers a function that is called when a device changes. The function is called from another thread:

```zig
try mixer.subscribe(Watcher, &watcher, Watcher.on_change);
defer mixer.unsubscribe();
```

## Linux

The methods in this section are only available on Linux. If the program also supports Windows, check `mantra.Mixer.capabilities` first.

`load_module` loads a module of the sound server. This example creates a virtual playback device:

```zig
const module = try mixer.load_module("module-null-sink", "sink_name=virtual");
defer mixer.unload_module(module) catch {};
```

If the program was terminated before the module was unloaded, `get_owner` returns the module that created the device.

`open_stream` opens a stream that records from a device or plays to it. The samples are 32-bit floats at 48 kHz:

```zig
const stream = try mixer.open_stream(&.{
    .channels = 1,
    .device = "virtual",
    .direction = .render,
    .name = "Example",
});

const written = try mixer.write_stream(stream, &samples);
```

`write_stream` returns the number of samples that were written. `read_stream` copies the recorded samples to a buffer and returns the number of samples. Call `pump_streams` in a loop while a stream is open. To wait for new data, use `poll` with the file descriptor from `get_stream_descriptor`.

`get_state` returns `running` while another application uses a device. For example, you can process the microphone only while the virtual device is in use.

## Testing

`mantra.MixerType(mantra.Fake)` has the same methods as `mantra.Mixer`, but it does not require an audio device. To test an error, call `mixer.platform.fault.arm(.devices_enumerate)`.
