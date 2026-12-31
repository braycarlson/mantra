# mantra

<p align="center">
    <em>An audio device library for Windows and Linux.</em>
</p>

<p align="center">
    <a href="build.zig.zon"><img alt="zig" src="https://img.shields.io/badge/zig-0.17.1%2B-blue.svg?style=flat-square"></a>
    <a href="docs/usage.md"><img alt="platform" src="https://img.shields.io/badge/platform-windows%20%7C%20linux-blue.svg?style=flat-square"></a>
    <a href="LICENSE"><img alt="license" src="https://img.shields.io/badge/license-MIT-blue.svg?style=flat-square"></a>
</p>

<p align="center">
    <a href="docs/usage.md"><strong>Documentation</strong></a>
</p>

<br>

mantra enumerates the capture and playback devices of a computer and reports when a device changes. The library can change the default device and control the volume and mute state of each device. On Linux, it can also record and play audio and create virtual devices. The backends use Core Audio on Windows and the PulseAudio protocol on Linux, which PipeWire also supports.
