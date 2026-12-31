const std = @import("std");

const device_module = @import("../../device.zig");
const sys = @import("sys.zig");
const tag = @import("tag.zig");

const assert = std.debug.assert;

const linux = std.os.linux;

const Tag = tag.Tag;
const Volume = u32;

pub const Error = error{
    Auth,
    Connect,
    Exhausted,
    Overflow,
    Protocol,
    Refused,
    Transport,
};

pub const Command = enum(u32) {
    err = 0,
    reply = 2,
    create_playback_stream = 3,
    delete_playback_stream = 4,
    create_record_stream = 5,
    delete_record_stream = 6,
    auth = 8,
    set_client_name = 9,
    get_server_info = 20,
    get_sink_info_list = 22,
    get_source_info_list = 24,
    get_sink_input_info_list = 30,
    get_source_output_info_list = 32,
    subscribe = 35,
    set_sink_volume = 36,
    set_source_volume = 38,
    set_sink_mute = 39,
    set_source_mute = 40,
    set_default_sink = 44,
    set_default_source = 45,
    load_module = 51,
    unload_module = 52,
    request = 61,
    overflow = 62,
    underflow = 63,
    playback_stream_killed = 64,
    record_stream_killed = 65,
    subscribe_event = 66,
    started = 86,
};

pub const Frame = struct {
    body: []const u8,
    channel: u32,
};

pub const protocol_version: u32 = 32;
pub const cookie_bytes: u32 = 256;
pub const descriptor_bytes: u32 = 20;
pub const frame_bytes_max: u32 = 16 * 1024 * 1024;
pub const packet_bytes_max: u32 = 256 * 1024;
pub const payload_bytes_max: u32 = 4096;
pub const path_bytes_max: u32 = 108;
pub const channel_packet: u32 = 0xffffffff;
pub const index_invalid: u32 = 0xffffffff;
pub const volume_norm: u32 = 0x10000;
pub const packets_max: u32 = 64;
pub const version_mask: u32 = 0x0000ffff;
pub const prologue_bytes: u32 = 10;
pub const subscription_mask_sink: u32 = 0x0001;
pub const subscription_mask_source: u32 = 0x0002;
pub const subscription_mask_sink_input: u32 = 0x0004;
pub const subscription_mask_source_output: u32 = 0x0008;
pub const subscription_mask_server: u32 = 0x0080;
pub const facility_mask: u32 = 0x000f;
pub const facility_sink: u32 = 0x0000;
pub const facility_source: u32 = 0x0001;
pub const facility_sink_input: u32 = 0x0002;
pub const facility_source_output: u32 = 0x0003;
pub const facility_server: u32 = 0x0007;
pub const change_mask: u32 = 0x0030;
pub const change_new: u32 = 0x0000;
pub const change_changed: u32 = 0x0010;
pub const change_removed: u32 = 0x0020;
pub const seek_relative: u32 = 0;
pub const state_idle: u32 = 1;
pub const state_running: u32 = 0;
pub const state_suspended: u32 = 2;
pub const streams_max: u32 = 1024;
const socket_env = "PULSE_SERVER";
const runtime_env = "XDG_RUNTIME_DIR";
const home_env = "HOME";
const socket_suffix = "/pulse/native";
const cookie_suffix = "/.config/pulse/cookie";
const unix_prefix = "unix:";

comptime {
    assert(cookie_bytes == 256);
    assert(descriptor_bytes == 20);
    assert(packet_bytes_max > payload_bytes_max);
    assert(frame_bytes_max % packet_bytes_max == 0);
    assert(path_bytes_max > socket_suffix.len);
    assert(volume_norm > 0);
    assert(packets_max > 0);
    assert(prologue_bytes == 10);
}

pub const Device = struct {
    channels: u8 = 1,
    index: u32 = 0,
    muted: bool = false,
    name: [device_module.id_bytes_max]u8 = @splat(0),
    name_len: u16 = 0,
    description: [device_module.name_bytes_max]u8 = @splat(0),
    description_len: u16 = 0,
    owner_module: u32 = index_invalid,
    state: device_module.Device.State = .unknown,
    streams_uncorked: u32 = 0,
    volume: u32 = 0,

    pub fn get_name(device: *const Device) []const u8 {
        return device.name[0..device.name_len];
    }

    pub fn get_description(device: *const Device) []const u8 {
        return device.description[0..device.description_len];
    }
};

pub const DeviceList = struct {
    count: u32 = 0,
    items: [device_module.count_max]Device = @splat(.{}),

    pub fn slice(list: *const DeviceList) []const Device {
        return list.items[0..list.count];
    }

    pub fn find(list: *const DeviceList, name: []const u8) ?*const Device {
        assert(list.count <= device_module.count_max);
        assert(name.len > 0);

        for (list.items[0..list.count]) |*device| {
            if (std.mem.eql(u8, device.get_name(), name)) return device;
        }

        return null;
    }

    pub fn attach(list: *DeviceList, stream: StreamInfo) void {
        assert(list.count <= device_module.count_max);

        if (stream.corked) return;

        for (list.items[0..list.count]) |*device| {
            if (device.index != stream.device) continue;

            device.streams_uncorked += 1;

            assert(device.streams_uncorked <= streams_max);

            return;
        }
    }
};

pub const StreamInfo = struct {
    corked: bool,
    device: u32,
};

pub const Defaults = struct {
    sink: [device_module.id_bytes_max]u8 = @splat(0),
    sink_len: u16 = 0,
    source: [device_module.id_bytes_max]u8 = @splat(0),
    source_len: u16 = 0,

    pub fn get_sink(defaults: *const Defaults) []const u8 {
        return defaults.sink[0..defaults.sink_len];
    }

    pub fn get_source(defaults: *const Defaults) []const u8 {
        return defaults.source[0..defaults.source_len];
    }
};

pub const Event = struct {
    facility: u32,
    change: u32,
};

pub fn to_pulse_volume(level: f32) u32 {
    assert(!std.math.isNan(level));

    const clamped = std.math.clamp(level, 0.0, 1.0);
    const scaled = @round(clamped * @as(f32, @floatFromInt(volume_norm)));
    const result: u32 = @intFromFloat(scaled);

    assert(result <= volume_norm);

    return result;
}

pub fn from_pulse_volume(value: Volume) f32 {
    const raw = @as(f32, @floatFromInt(value)) / @as(f32, @floatFromInt(volume_norm));
    const result = std.math.clamp(raw, 0.0, 1.0);

    assert(result >= 0.0);
    assert(result <= 1.0);

    return result;
}

pub const Connection = struct {
    packet: [packet_bytes_max]u8,
    payload: [payload_bytes_max]u8,
    sequence: u32,
    socket: ?sys.Fd,
    version: u32,

    pub fn init(connection: *Connection) void {
        connection.sequence = 0;
        connection.socket = null;
        connection.version = protocol_version;

        assert(connection.socket == null);
        assert(connection.version == protocol_version);
    }

    pub fn open(connection: *Connection, client: []const u8) Error!void {
        assert(connection.socket == null);
        assert(client.len > 0);

        var storage: [path_bytes_max]u8 = undefined;

        const path = resolve_socket(&storage) orelse {
            return Error.Connect;
        };

        try connection.connect(path);
        errdefer connection.close();

        try connection.authenticate();
        try connection.set_client_name(client);

        assert(connection.socket != null);
    }

    pub fn close(connection: *Connection) void {
        const handle = connection.socket orelse return;

        connection.socket = null;

        sys.close(handle);

        assert(connection.socket == null);
    }

    pub fn is_open(connection: *const Connection) bool {
        return connection.socket != null;
    }

    pub fn list(connection: *Connection, command: Command, out: *DeviceList) Error!void {
        assert(command == .get_sink_info_list or command == .get_source_info_list);

        var writer = tag.Writer.init(&connection.payload);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        const reply = try connection.request(command, body);
        const formats_from: u32 = if (command == .get_sink_info_list) 21 else 22;

        var reader = tag.Reader.init(reply);

        out.count = 0;

        while (out.count < device_module.count_max) {
            if (reader.is_empty()) {
                break;
            }

            const device = read_device(&reader, connection.version, formats_from) catch {
                return Error.Protocol;
            };

            out.items[out.count] = device;
            out.count += 1;
        }

        if (!reader.is_empty()) {
            return Error.Exhausted;
        }

        assert(out.count <= device_module.count_max);
    }

    pub fn defaults(connection: *Connection, out: *Defaults) Error!void {
        var writer = tag.Writer.init(&connection.payload);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        const reply = try connection.request(.get_server_info, body);

        var reader = tag.Reader.init(reply);
        var index: u32 = 0;

        while (index < 4) : (index += 1) {
            _ = reader.read_string() catch {
                return Error.Protocol;
            };
        }

        reader.skip() catch {
            return Error.Protocol;
        };

        const sink = reader.read_string() catch {
            return Error.Protocol;
        };

        const source = reader.read_string() catch {
            return Error.Protocol;
        };

        out.sink_len = copy_into(&out.sink, sink);
        out.source_len = copy_into(&out.source, source);
    }

    pub fn set_mute(
        connection: *Connection,
        command: Command,
        name: []const u8,
        muted: bool,
    ) Error!void {
        assert(command == .set_sink_mute or command == .set_source_mute);
        assert(name.len > 0);

        var writer = tag.Writer.init(&connection.payload);

        writer.put_u32(index_invalid);
        writer.put_string(name);
        writer.put_boolean(muted);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        _ = try connection.request(command, body);
    }

    pub fn set_volume(
        connection: *Connection,
        command: Command,
        name: []const u8,
        channels: u8,
        level: u32,
    ) Error!void {
        assert(command == .set_sink_volume or command == .set_source_volume);
        assert(name.len > 0);
        assert(channels > 0);
        assert(level <= volume_norm);

        var writer = tag.Writer.init(&connection.payload);

        writer.put_u32(index_invalid);
        writer.put_string(name);
        writer.put_cvolume(channels, level);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        _ = try connection.request(command, body);
    }

    pub fn set_default(connection: *Connection, command: Command, name: []const u8) Error!void {
        assert(command == .set_default_sink or command == .set_default_source);
        assert(name.len > 0);

        var writer = tag.Writer.init(&connection.payload);

        writer.put_string(name);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        _ = try connection.request(command, body);
    }

    pub fn count_streams(connection: *Connection, command: Command, out: *DeviceList) Error!void {
        assert(command == .get_sink_input_info_list or command == .get_source_output_info_list);
        assert(out.count <= device_module.count_max);

        var writer = tag.Writer.init(&connection.payload);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        const reply = try connection.request(command, body);

        var reader = tag.Reader.init(reply);
        var record: u32 = 0;

        while (record < streams_max) : (record += 1) {
            if (reader.is_empty()) {
                return;
            }

            const stream = read_stream(&reader, connection.version, command) catch {
                return Error.Protocol;
            };

            out.attach(stream);
        }

        if (!reader.is_empty()) {
            return Error.Exhausted;
        }
    }

    pub fn subscribe(connection: *Connection, mask: u32) Error!void {
        const known = subscription_mask_sink |
            subscription_mask_source |
            subscription_mask_sink_input |
            subscription_mask_source_output |
            subscription_mask_server;

        assert(mask != 0);
        assert(mask & ~known == 0);

        var writer = tag.Writer.init(&connection.payload);

        writer.put_u32(mask);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        _ = try connection.request(.subscribe, body);
    }

    pub fn read_event(connection: *Connection, event: *Event) Error!bool {
        const packet = try connection.receive();

        var reader = tag.Reader.init(packet);

        const command = reader.read_u32() catch {
            return Error.Protocol;
        };

        _ = reader.read_u32() catch {
            return Error.Protocol;
        };

        if (command != @backingInt(Command.subscribe_event)) {
            return false;
        }

        const raw = reader.read_u32() catch {
            return Error.Protocol;
        };

        event.* = .{
            .facility = raw & facility_mask,
            .change = raw & change_mask,
        };

        assert(event.facility <= facility_mask);

        return true;
    }

    fn connect(connection: *Connection, path: []const u8) Error!void {
        assert(path.len > 0);
        assert(path.len < path_bytes_max);

        const handle = sys.unix_socket() catch {
            return Error.Connect;
        };

        errdefer sys.close(handle);

        var address = linux.sockaddr.un{ .family = linux.AF.UNIX, .path = undefined };

        @memset(&address.path, 0);
        @memcpy(address.path[0..path.len], path);

        sys.connect(handle, &address, @sizeOf(linux.sockaddr.un)) catch {
            return Error.Connect;
        };

        connection.socket = handle;
    }

    fn authenticate(connection: *Connection) Error!void {
        var cookie: [cookie_bytes]u8 = @splat(0);

        load_cookie(&cookie);

        var writer = tag.Writer.init(&connection.payload);

        writer.put_u32(protocol_version);
        writer.put_arbitrary(&cookie);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        const reply = connection.request(.auth, body) catch {
            return Error.Auth;
        };

        var reader = tag.Reader.init(reply);

        const remote = reader.read_u32() catch {
            return Error.Auth;
        };

        connection.version = @min(protocol_version, remote & version_mask);

        assert(connection.version <= protocol_version);
    }

    fn set_client_name(connection: *Connection, client: []const u8) Error!void {
        assert(client.len > 0);

        const entries = [_]tag.Property{
            .{ .key = "application.name", .value = client },
        };

        var writer = tag.Writer.init(&connection.payload);

        writer.put_proplist(&entries);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        _ = try connection.request(.set_client_name, body);
    }

    pub fn load_module(connection: *Connection, name: []const u8, arguments: []const u8) Error!u32 {
        assert(name.len > 0);
        assert(arguments.len < payload_bytes_max);

        var writer = tag.Writer.init(&connection.payload);

        writer.put_string(name);
        writer.put_string(arguments);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        const reply = try connection.request(.load_module, body);

        var reader = tag.Reader.init(reply);

        const index = reader.read_u32() catch {
            return Error.Protocol;
        };

        if (index == index_invalid) {
            return Error.Protocol;
        }

        return index;
    }

    pub fn unload_module(connection: *Connection, index: u32) Error!void {
        assert(index != index_invalid);

        var writer = tag.Writer.init(&connection.payload);

        writer.put_u32(index);

        const body = writer.written() catch {
            return Error.Overflow;
        };

        _ = try connection.request(.unload_module, body);
    }

    pub fn send_command(connection: *Connection, command: Command, body: []const u8) Error!u32 {
        assert(body.len <= payload_bytes_max);

        const handle = connection.socket orelse {
            return Error.Transport;
        };

        connection.sequence +%= 1;

        const serial = connection.sequence;

        var header: [descriptor_bytes + prologue_bytes]u8 = undefined;

        const length: u32 = @intCast(body.len + prologue_bytes);

        descriptor_encode(
            header[0..descriptor_bytes],
            .{ .channel = channel_packet, .length = length },
        );

        header[20] = @backingInt(Tag.uint32);

        std.mem.writeInt(u32, header[21..25], @backingInt(command), .big);

        header[25] = @backingInt(Tag.uint32);

        std.mem.writeInt(u32, header[26..30], serial, .big);

        sys.write_all(handle, &header) catch {
            return Error.Transport;
        };

        sys.write_all(handle, body) catch {
            return Error.Transport;
        };

        return serial;
    }

    pub fn send_memblock(connection: *Connection, channel: u32, data: []const u8) Error!void {
        assert(channel != channel_packet);
        assert(data.len > 0);
        assert(data.len <= packet_bytes_max);

        const handle = connection.socket orelse {
            return Error.Transport;
        };

        var descriptor: [descriptor_bytes]u8 = undefined;

        descriptor_encode(&descriptor, .{ .channel = channel, .length = @intCast(data.len) });

        sys.write_all(handle, &descriptor) catch {
            return Error.Transport;
        };

        sys.write_all(handle, data) catch {
            return Error.Transport;
        };
    }

    fn request(connection: *Connection, command: Command, body: []const u8) Error![]const u8 {
        assert(body.len <= payload_bytes_max);

        const serial = try connection.send_command(command, body);
        var attempts: u32 = 0;

        while (attempts < packets_max) : (attempts += 1) {
            const packet = try connection.receive();

            var reader = tag.Reader.init(packet);

            const reply_command = reader.read_u32() catch {
                return Error.Protocol;
            };

            const reply_serial = reader.read_u32() catch {
                return Error.Protocol;
            };

            if (reply_serial != serial) {
                continue;
            }

            if (reply_command == @backingInt(Command.err)) {
                return Error.Refused;
            }

            if (reply_command != @backingInt(Command.reply)) {
                return Error.Protocol;
            }

            return packet[reader.offset..];
        }

        return Error.Protocol;
    }

    fn receive(connection: *Connection) Error![]const u8 {
        const frame = try connection.receive_frame();

        assert(frame.body.len <= packet_bytes_max);

        return frame.body;
    }

    pub fn receive_frame(connection: *Connection) Error!Frame {
        const handle = connection.socket orelse {
            return Error.Transport;
        };

        var descriptor: [descriptor_bytes]u8 = undefined;

        sys.read_all(handle, &descriptor) catch {
            return Error.Transport;
        };

        const length = std.mem.readInt(u32, descriptor[0..4], .big);
        const channel = std.mem.readInt(u32, descriptor[4..8], .big);

        if (length > packet_bytes_max) {
            try connection.discard(handle, length);

            return Error.Exhausted;
        }

        if (length == 0) {
            return .{ .body = connection.packet[0..0], .channel = channel };
        }

        const body = connection.packet[0..length];

        sys.read_all(handle, body) catch {
            return Error.Transport;
        };

        return .{ .body = body, .channel = channel };
    }

    fn discard(connection: *Connection, handle: sys.Fd, length: u32) Error!void {
        assert(connection.socket == handle);
        assert(length > packet_bytes_max);

        if (length > frame_bytes_max) {
            connection.close();

            return Error.Protocol;
        }

        const chunks = @divCeil(length, packet_bytes_max);

        assert(chunks <= frame_bytes_max / packet_bytes_max);

        var chunk_index: u32 = 0;

        while (chunk_index < chunks) : (chunk_index += 1) {
            const start = chunk_index * packet_bytes_max;
            const size = @min(packet_bytes_max, length - start);

            sys.read_all(handle, connection.packet[0..size]) catch {
                return Error.Transport;
            };
        }
    }
};

pub const Descriptor = struct {
    channel: u32,
    length: u32,
};

pub fn descriptor_encode(buffer: *[descriptor_bytes]u8, descriptor: Descriptor) void {
    assert(descriptor.length <= packet_bytes_max);
    assert(buffer.len == descriptor_bytes);

    std.mem.writeInt(u32, buffer[0..4], descriptor.length, .big);
    std.mem.writeInt(u32, buffer[4..8], descriptor.channel, .big);
    std.mem.writeInt(u32, buffer[8..12], 0, .big);
    std.mem.writeInt(u32, buffer[12..16], 0, .big);
    std.mem.writeInt(u32, buffer[16..20], seek_relative, .big);
}

pub const ports_max: u32 = 64;
pub const formats_max: u32 = 32;

pub fn read_device(reader: *tag.Reader, version: u32, formats_from: u32) tag.Error!Device {
    var device = Device{};

    device.index = try reader.read_u32();

    const name = try reader.read_string();
    const description = try reader.read_string();

    device.name_len = copy_into(&device.name, name);
    device.description_len = copy_into(&device.description, description);

    try reader.skip();
    try reader.skip();

    device.owner_module = try reader.read_u32();

    const volume = try reader.read_cvolume();

    device.channels = volume.channels;
    device.volume = volume.level;
    device.muted = try reader.read_boolean();

    _ = try reader.read_u32();
    _ = try reader.read_string();

    try reader.skip();

    _ = try reader.read_string();
    _ = try reader.read_u32();

    if (version >= 13) {
        try reader.skip();
        try reader.skip();
    }

    if (version >= 15) {
        try reader.skip();

        device.state = state_of(try reader.read_u32());

        _ = try reader.read_u32();
        _ = try reader.read_u32();
    }

    if (version >= 16) {
        try read_ports(reader, version);
    }

    if (version >= formats_from) {
        try read_formats(reader);
    }

    return device;
}

fn state_of(raw: u32) device_module.Device.State {
    const result: device_module.Device.State = switch (raw) {
        state_running => .running,
        state_idle => .idle,
        state_suspended => .suspended,
        else => .unknown,
    };

    return result;
}

fn read_ports(reader: *tag.Reader, version: u32) tag.Error!void {
    const count = try reader.read_u32();

    if (count > ports_max) {
        return tag.Error.Unexpected;
    }

    var index: u32 = 0;

    while (index < count) : (index += 1) {
        _ = try reader.read_string();
        _ = try reader.read_string();
        _ = try reader.read_u32();

        if (version >= 24) {
            _ = try reader.read_u32();
        }

        if (version >= 34) {
            _ = try reader.read_string();
            _ = try reader.read_u32();
        }
    }

    _ = try reader.read_string();
}

fn read_formats(reader: *tag.Reader) tag.Error!void {
    const count = try reader.read_u8();

    if (count > formats_max) {
        return tag.Error.Unexpected;
    }

    var index: u8 = 0;

    while (index < count) : (index += 1) {
        try reader.skip();
    }
}

fn read_stream(reader: *tag.Reader, version: u32, command: Command) tag.Error!StreamInfo {
    assert(command == .get_sink_input_info_list or command == .get_source_output_info_list);

    const result = switch (command) {
        .get_sink_input_info_list => try read_sink_input(reader, version),
        .get_source_output_info_list => try read_source_output(reader, version),
        else => unreachable,
    };

    return result;
}

pub fn read_sink_input(reader: *tag.Reader, version: u32) tag.Error!StreamInfo {
    var result: StreamInfo = .{ .corked = false, .device = index_invalid };

    _ = try reader.read_u32();
    _ = try reader.read_string();
    _ = try reader.read_u32();
    _ = try reader.read_u32();

    result.device = try reader.read_u32();

    try reader.skip();
    try reader.skip();
    try reader.skip();
    try reader.skip();
    try reader.skip();

    _ = try reader.read_string();
    _ = try reader.read_string();

    if (version >= 11) _ = try reader.read_boolean();
    if (version >= 13) try reader.skip();
    if (version >= 19) result.corked = try reader.read_boolean();

    if (version >= 20) {
        _ = try reader.read_boolean();
        _ = try reader.read_boolean();
    }

    if (version >= 21) try reader.skip();

    return result;
}

pub fn read_source_output(reader: *tag.Reader, version: u32) tag.Error!StreamInfo {
    var result: StreamInfo = .{ .corked = false, .device = index_invalid };

    _ = try reader.read_u32();
    _ = try reader.read_string();
    _ = try reader.read_u32();
    _ = try reader.read_u32();

    result.device = try reader.read_u32();

    try reader.skip();
    try reader.skip();
    try reader.skip();
    try reader.skip();

    _ = try reader.read_string();
    _ = try reader.read_string();

    if (version >= 13) try reader.skip();
    if (version >= 19) result.corked = try reader.read_boolean();

    if (version >= 22) {
        try reader.skip();

        _ = try reader.read_boolean();
        _ = try reader.read_boolean();
        _ = try reader.read_boolean();

        try reader.skip();
    }

    return result;
}

fn copy_into(buffer: []u8, text: ?[]const u8) u16 {
    assert(buffer.len > 0);
    assert(buffer.len <= std.math.maxInt(u16));
    if (text) |received| assert(received.len <= packet_bytes_max);

    const source = text orelse return 0;
    const length: u16 = @intCast(@min(source.len, buffer.len));

    @memcpy(buffer[0..length], source[0..length]);

    assert(length <= buffer.len);

    return length;
}

fn load_cookie(buffer: *[cookie_bytes]u8) void {
    var environ: sys.Environ = .{};
    var storage: [path_bytes_max * 2]u8 = undefined;

    environ.load();

    const home = environ.get(home_env) orelse return;

    const path = std.mem.printSentinel(
        &storage,
        "{s}{s}",
        .{ home, cookie_suffix },
        0,
    ) catch |err| switch (err) {
        error.NoSpaceLeft => return,
    };

    const handle = sys.open_read(path.ptr) catch |err| switch (err) {
        error.Failed, error.Interrupted => return,
    };

    defer sys.close(handle);

    var filled: usize = 0;
    var attempts: u32 = 0;

    while (attempts < cookie_bytes) : (attempts += 1) {
        if (filled >= cookie_bytes) {
            return;
        }

        const count = sys.read(handle, buffer[filled..]) catch |err| switch (err) {
            error.Failed, error.Interrupted => return,
        };

        if (count == 0) {
            return;
        }

        filled += count;
    }
}

fn resolve_socket(buffer: *[path_bytes_max]u8) ?[]const u8 {
    var environ: sys.Environ = .{};

    environ.load();

    if (environ.get(socket_env)) |value| {
        if (value.len > 0) {
            const trimmed = if (std.mem.startsWith(u8, value, unix_prefix))
                value[unix_prefix.len..]
            else
                value;

            if (std.mem.startsWith(u8, trimmed, "/")) {
                if (trimmed.len < path_bytes_max) {
                    @memcpy(buffer[0..trimmed.len], trimmed);

                    return buffer[0..trimmed.len];
                }
            }
        }
    }

    const runtime = environ.get(runtime_env) orelse return null;

    const path = std.mem.print(
        buffer,
        "{s}{s}",
        .{ runtime, socket_suffix },
    ) catch |err| switch (err) {
        error.NoSpaceLeft => return null,
    };

    return path;
}

const testing = std.testing;

test "the volume mapping is the percentage every PulseAudio front end shows" {
    try testing.expectEqual(@as(u32, 0), to_pulse_volume(0.0));
    try testing.expectEqual(volume_norm, to_pulse_volume(1.0));
    try testing.expectEqual(volume_norm / 2, to_pulse_volume(0.5));

    try testing.expectEqual(@as(f32, 0.0), from_pulse_volume(0));
    try testing.expectEqual(@as(f32, 1.0), from_pulse_volume(volume_norm));
    try testing.expectEqual(@as(f32, 0.5), from_pulse_volume(volume_norm / 2));
}

test "the volume mapping clamps both directions at the seam" {
    try testing.expectEqual(volume_norm, to_pulse_volume(4.0));
    try testing.expectEqual(@as(u32, 0), to_pulse_volume(-1.0));
    try testing.expectEqual(@as(f32, 1.0), from_pulse_volume(volume_norm * 3));
}

test "the volume mapping round trips within one step" {
    var index: u32 = 0;

    while (index <= 100) : (index += 1) {
        const level = @as(f32, @floatFromInt(index)) / 100.0;
        const back = from_pulse_volume(to_pulse_volume(level));

        try testing.expect(@abs(back - level) < 0.001);
    }
}

test "a fresh connection owns no socket" {
    var connection: Connection = undefined;

    connection.init();

    try testing.expect(!connection.is_open());

    connection.close();

    try testing.expect(!connection.is_open());
}

test "the command numbers match the native protocol" {
    try testing.expectEqual(@as(u32, 8), @backingInt(Command.auth));
    try testing.expectEqual(@as(u32, 9), @backingInt(Command.set_client_name));
    try testing.expectEqual(@as(u32, 20), @backingInt(Command.get_server_info));
    try testing.expectEqual(@as(u32, 22), @backingInt(Command.get_sink_info_list));
    try testing.expectEqual(@as(u32, 24), @backingInt(Command.get_source_info_list));
    try testing.expectEqual(@as(u32, 35), @backingInt(Command.subscribe));
    try testing.expectEqual(@as(u32, 39), @backingInt(Command.set_sink_mute));
    try testing.expectEqual(@as(u32, 40), @backingInt(Command.set_source_mute));
    try testing.expectEqual(@as(u32, 44), @backingInt(Command.set_default_sink));
    try testing.expectEqual(@as(u32, 45), @backingInt(Command.set_default_source));
    try testing.expectEqual(@as(u32, 66), @backingInt(Command.subscribe_event));
    try testing.expectEqual(@as(u32, 3), @backingInt(Command.create_playback_stream));
    try testing.expectEqual(@as(u32, 4), @backingInt(Command.delete_playback_stream));
    try testing.expectEqual(@as(u32, 5), @backingInt(Command.create_record_stream));
    try testing.expectEqual(@as(u32, 6), @backingInt(Command.delete_record_stream));
    try testing.expectEqual(@as(u32, 51), @backingInt(Command.load_module));
    try testing.expectEqual(@as(u32, 52), @backingInt(Command.unload_module));
    try testing.expectEqual(@as(u32, 61), @backingInt(Command.request));
    try testing.expectEqual(@as(u32, 62), @backingInt(Command.overflow));
    try testing.expectEqual(@as(u32, 63), @backingInt(Command.underflow));
    try testing.expectEqual(@as(u32, 64), @backingInt(Command.playback_stream_killed));
    try testing.expectEqual(@as(u32, 65), @backingInt(Command.record_stream_killed));
    try testing.expectEqual(@as(u32, 86), @backingInt(Command.started));
}

test "a memblock descriptor carries its length, channel, and a relative seek" {
    var descriptor: [descriptor_bytes]u8 = undefined;

    descriptor_encode(&descriptor, .{ .channel = 7, .length = 3840 });

    const expected = [_]u8{
        0x00, 0x00, 0x0f, 0x00,
        0x00, 0x00, 0x00, 0x07,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };

    try testing.expectEqualSlices(u8, &expected, &descriptor);
}

test "a command packet descriptor uses the control channel" {
    var descriptor: [descriptor_bytes]u8 = undefined;

    descriptor_encode(&descriptor, .{ .channel = channel_packet, .length = prologue_bytes });

    try testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x0a }, descriptor[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0xff, 0xff }, descriptor[4..8]);
}

const Record = struct {
    bytes: [record_bytes_max]u8 = undefined,
    len: usize = 0,

    fn put(record: *Record, chunk: []const u8) void {
        assert(record.len + chunk.len <= record_bytes_max);

        @memcpy(record.bytes[record.len..][0..chunk.len], chunk);

        record.len += chunk.len;
    }

    fn slice(record: *const Record) []const u8 {
        assert(record.len <= record_bytes_max);

        return record.bytes[0..record.len];
    }
};

const record_bytes_max: usize = 512;
const record_base = [_]u8{ 'L', 0, 0, 0, 7 } ++
    "tvirtual\x00" ++
    "tVirtual\x00" ++
    [_]u8{ 'a', 5, 2, 0, 0, 0xbb, 0x80 } ++
    [_]u8{ 'm', 2, 1, 2 } ++
    [_]u8{ 'L', 0, 0, 0, 3 } ++
    [_]u8{ 'v', 2, 0, 0, 0x80, 0, 0, 0, 0x80, 0 } ++
    [_]u8{'1'} ++
    [_]u8{ 'L', 0, 0, 0, 8 } ++
    "tvirtual.monitor\x00" ++
    [_]u8{ 'U', 0, 0, 0, 0, 0, 0, 0x4e, 0x20 } ++
    "tPipeWire\x00" ++
    [_]u8{ 'L', 0, 0, 0, 0x26 };
const record_proplist = [_]u8{ 'P', 't', 'k', 0, 'L', 0, 0, 0, 2, 'x', 0, 0, 0, 2, 'v', 0, 'N' };
const record_latency_configured = [_]u8{ 'U', 0, 0, 0, 0, 0, 0, 0, 0 };
const record_volume_base = [_]u8{ 'V', 0, 1, 0, 0 };
const record_volume_steps = [_]u8{ 'L', 0, 1, 0, 1 };
const record_card = [_]u8{ 'L', 0xff, 0xff, 0xff, 0xff };
const record_ports = [_]u8{ 'L', 0, 0, 0, 1 } ++
    "tanalog-output\x00" ++
    "tAnalog Output\x00" ++
    [_]u8{ 'L', 0, 0, 0, 100 } ++
    [_]u8{ 'L', 0, 0, 0, 2 } ++
    "tanalog-output\x00";
const record_formats = [_]u8{ 'B', 1, 'f', 'B', 1, 'P', 'N' };

fn record_encode(record: *Record, version: u32, state: []const u8) void {
    assert(version == 14 or version == 32);
    assert(state.len == 5);

    record.put(record_base);
    record.put(&record_proplist);
    record.put(&record_latency_configured);

    if (version == 32) {
        record.put(&record_volume_base);
        record.put(state);
        record.put(&record_volume_steps);
        record.put(&record_card);
        record.put(record_ports);
        record.put(&record_formats);
    }
}

fn record_state(value: u32) [5]u8 {
    var result: [5]u8 = .{ 'L', 0, 0, 0, 0 };

    std.mem.writeInt(u32, result[1..5], value, .big);

    assert(result[0] == 'L');

    return result;
}

test "a sink record at protocol 32 carries its run state between the base volume and the steps" {
    var record = Record{};

    record_encode(&record, 32, &record_state(1));

    var reader = tag.Reader.init(record.slice());
    const device = try read_device(&reader, 32, 21);

    try testing.expect(reader.is_empty());
    try testing.expectEqual(@as(u32, 7), device.index);
    try testing.expectEqual(@as(u32, 3), device.owner_module);
    try testing.expectEqualStrings("virtual", device.get_name());
    try testing.expectEqualStrings("Virtual", device.get_description());
    try testing.expectEqual(@as(u8, 2), device.channels);
    try testing.expectEqual(@as(u32, 0x8000), device.volume);
    try testing.expect(device.muted);
    try testing.expectEqual(device_module.Device.State.idle, device.state);
}

test "each wire state maps to its run state in sink and source records alike" {
    const State = device_module.Device.State;

    const cases = [_]struct { u32, State }{
        .{ 0, .running },
        .{ 1, .idle },
        .{ 2, .suspended },
        .{ 3, .unknown },
        .{ 0xffff_ffff, .unknown },
        .{ 0xffff_fffe, .unknown },
        .{ 0xffff_fffd, .unknown },
    };

    for (cases) |case| {
        var record = Record{};

        record_encode(&record, 32, &record_state(case[0]));

        var sink = tag.Reader.init(record.slice());
        var source = tag.Reader.init(record.slice());

        try testing.expectEqual(case[1], (try read_device(&sink, 32, 21)).state);
        try testing.expectEqual(case[1], (try read_device(&source, 32, 22)).state);
        try testing.expect(sink.is_empty());
        try testing.expect(source.is_empty());
    }
}

test "a record from before protocol 15 carries no run state" {
    var record = Record{};

    record_encode(&record, 14, &record_state(0));

    var reader = tag.Reader.init(record.slice());
    const device = try read_device(&reader, 14, 21);

    try testing.expect(reader.is_empty());
    try testing.expectEqualStrings("virtual", device.get_name());
    try testing.expectEqual(device_module.Device.State.unknown, device.state);
}

test "a run state of the wrong type is refused rather than read" {
    var record = Record{};

    record_encode(&record, 32, &.{ 'V', 0, 0, 0, 1 });

    var reader = tag.Reader.init(record.slice());

    try testing.expectError(tag.Error.Unexpected, read_device(&reader, 32, 21));
}

const StreamKind = enum {
    sink_input,
    source_output,
};

const stream_head = [_]u8{ 'L', 0, 0, 0, 0x2a } ++
    "tPlayback\x00" ++
    [_]u8{ 'L', 0xff, 0xff, 0xff, 0xff } ++
    [_]u8{ 'L', 0, 0, 0, 5 };
const stream_spec = [_]u8{ 'a', 5, 1, 0, 0, 0xbb, 0x80, 'm', 1, 0 };
const stream_volume = [_]u8{ 'v', 1, 0, 1, 0, 0 };
const stream_latency = [_]u8{ 'U', 0, 0, 0, 0, 0, 0, 0x27, 0x10, 'U', 0, 0, 0, 0, 0, 0, 0, 0 };
const stream_methods = "tspeex-float-1\x00" ++ "tPipeWire\x00";
const stream_format = [_]u8{ 'f', 'B', 1, 'P', 'N' };

fn stream_encode(record: *Record, kind: StreamKind, version: u32, device: u32, corked: bool) void {
    assert(version == 18 or version == 32);

    var device_field: [5]u8 = .{ 'L', 0, 0, 0, 0 };

    std.mem.writeInt(u32, device_field[1..5], device, .big);

    record.put(stream_head);
    record.put(&device_field);
    record.put(&stream_spec);

    if (kind == .sink_input) record.put(&stream_volume);

    record.put(&stream_latency);
    record.put(stream_methods);

    if (kind == .sink_input) record.put(&.{'0'});

    record.put(&record_proplist);

    if (version == 18) return;

    record.put(if (corked) &.{'1'} else &.{'0'});

    if (kind == .source_output) record.put(&stream_volume);
    if (kind == .source_output) record.put(&.{'0'});

    record.put(&.{ '1', '1' });
    record.put(&stream_format);
}

test "a sink input record at protocol 32 names its sink and whether it is corked" {
    var record = Record{};

    stream_encode(&record, .sink_input, 32, 9, true);

    var reader = tag.Reader.init(record.slice());
    const stream = try read_sink_input(&reader, 32);

    try testing.expect(reader.is_empty());
    try testing.expectEqual(@as(u32, 9), stream.device);
    try testing.expect(stream.corked);
}

test "a source output record at protocol 32 names its source and whether it is corked" {
    var record = Record{};

    stream_encode(&record, .source_output, 32, 12, false);

    var reader = tag.Reader.init(record.slice());
    const stream = try read_source_output(&reader, 32);

    try testing.expect(reader.is_empty());
    try testing.expectEqual(@as(u32, 12), stream.device);
    try testing.expect(!stream.corked);
}

test "a stream record from before protocol 19 is never corked" {
    var sink_record = Record{};
    var source_record = Record{};

    stream_encode(&sink_record, .sink_input, 18, 3, true);
    stream_encode(&source_record, .source_output, 18, 4, true);

    var sink = tag.Reader.init(sink_record.slice());
    var source = tag.Reader.init(source_record.slice());
    const playback = try read_sink_input(&sink, 18);
    const capture = try read_source_output(&source, 18);

    try testing.expect(sink.is_empty());
    try testing.expect(source.is_empty());
    try testing.expect(!playback.corked);
    try testing.expect(!capture.corked);
    try testing.expectEqual(@as(u32, 3), playback.device);
    try testing.expectEqual(@as(u32, 4), capture.device);
}

test "a sink input record read as a source output is refused" {
    var record = Record{};

    stream_encode(&record, .sink_input, 32, 9, false);

    var reader = tag.Reader.init(record.slice());

    try testing.expectError(tag.Error.Unexpected, read_source_output(&reader, 32));
}

test "only an uncorked stream attaches, and only to the device it names" {
    var list = DeviceList{};

    list.items[0].index = 3;
    list.items[1].index = 9;
    list.count = 2;

    list.attach(.{ .corked = false, .device = 9 });
    list.attach(.{ .corked = false, .device = 9 });
    list.attach(.{ .corked = true, .device = 9 });
    list.attach(.{ .corked = false, .device = 77 });
    list.attach(.{ .corked = false, .device = index_invalid });

    try testing.expectEqual(@as(u32, 0), list.items[0].streams_uncorked);
    try testing.expectEqual(@as(u32, 2), list.items[1].streams_uncorked);
}

test "the stream list commands and subscription masks match the native protocol" {
    try testing.expectEqual(@as(u32, 30), @backingInt(Command.get_sink_input_info_list));
    try testing.expectEqual(@as(u32, 32), @backingInt(Command.get_source_output_info_list));
    try testing.expectEqual(@as(u32, 0x0004), subscription_mask_sink_input);
    try testing.expectEqual(@as(u32, 0x0008), subscription_mask_source_output);
    try testing.expectEqual(@as(u32, 2), facility_sink_input);
    try testing.expectEqual(@as(u32, 3), facility_source_output);
}

fn frames_write(fd: sys.Fd, length: u32) sys.Error!void {
    assert(fd >= 0);
    assert(length > packet_bytes_max);
    assert(length <= frame_bytes_max);

    defer sys.close(fd);

    var header: [descriptor_bytes]u8 = @splat(0);

    std.mem.writeInt(u32, header[0..4], length, .big);
    std.mem.writeInt(u32, header[4..8], channel_packet, .big);

    try sys.write_all(fd, &header);

    const chunk_bytes: u32 = 4096;
    const zeros: [chunk_bytes]u8 = @splat(0);
    const chunks = @divCeil(length, chunk_bytes);
    var chunk_index: u32 = 0;

    while (chunk_index < chunks) : (chunk_index += 1) {
        const size = @min(chunk_bytes, length - chunk_index * chunk_bytes);

        try sys.write_all(fd, zeros[0..size]);
    }

    var tail: [descriptor_bytes]u8 = undefined;

    descriptor_encode(&tail, .{ .channel = channel_packet, .length = 5 });

    try sys.write_all(fd, &tail);
    try sys.write_all(fd, &.{ 'L', 0, 0, 0, 7 });
}

test "an oversize frame is discarded whole and the frame after it still arrives" {
    var descriptors: [2]sys.Fd = undefined;

    try testing.expect(sys.ok(std.os.linux.pipe2(&descriptors, .{ .CLOEXEC = true })));

    const length = packet_bytes_max + 100;

    const writer = std.Thread.spawn(.{}, frames_write, .{ descriptors[1], length }) catch |err| {
        sys.close(descriptors[0]);
        sys.close(descriptors[1]);

        return err;
    };

    defer writer.join();
    defer sys.close(descriptors[0]);

    const connection = try testing.allocator.create(Connection);
    defer testing.allocator.destroy(connection);

    connection.init();
    connection.socket = descriptors[0];

    try testing.expectError(Error.Exhausted, connection.receive_frame());

    const frame = try connection.receive_frame();

    try testing.expectEqual(channel_packet, frame.channel);
    try testing.expectEqualSlices(u8, &.{ 'L', 0, 0, 0, 7 }, frame.body);
    try testing.expect(connection.is_open());
}

test "a frame beyond the protocol bound closes the connection" {
    var descriptors: [2]sys.Fd = undefined;

    try testing.expect(sys.ok(std.os.linux.pipe2(&descriptors, .{ .CLOEXEC = true })));

    defer sys.close(descriptors[1]);

    var header: [descriptor_bytes]u8 = @splat(0);

    std.mem.writeInt(u32, header[0..4], frame_bytes_max + 1, .big);
    std.mem.writeInt(u32, header[4..8], channel_packet, .big);

    try sys.write_all(descriptors[1], &header);

    const connection = try testing.allocator.create(Connection);
    defer testing.allocator.destroy(connection);

    connection.init();
    connection.socket = descriptors[0];

    try testing.expectError(Error.Protocol, connection.receive_frame());
    try testing.expect(!connection.is_open());
}

test "the wire states are the values in the protocol definition" {
    try testing.expectEqual(@as(u32, 0), state_running);
    try testing.expectEqual(@as(u32, 1), state_idle);
    try testing.expectEqual(@as(u32, 2), state_suspended);
}
