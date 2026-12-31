const std = @import("std");

const assert = std.debug.assert;

pub const Error = error{
    Overflow,
    Truncated,
    Unexpected,
};

pub const Tag = enum(u8) {
    invalid = 0,
    boolean_false = '0',
    boolean_true = '1',
    string_null = 'N',
    uint8 = 'B',
    proplist = 'P',
    uint64 = 'R',
    timeval = 'T',
    usec = 'U',
    volume = 'V',
    uint32 = 'L',
    sample_spec = 'a',
    format_info = 'f',
    channel_map = 'm',
    int64 = 'r',
    string = 't',
    cvolume = 'v',
    arbitrary = 'x',
};

pub const channels_max: u8 = 32;
pub const nesting_max: u32 = 8;
pub const proplist_entries_max: u32 = 1024;

comptime {
    assert(channels_max > 0);
    assert(nesting_max > 0);
    assert(proplist_entries_max > 0);
}

pub const Writer = struct {
    buffer: []u8,
    len: usize = 0,
    overflow: bool = false,

    pub fn init(buffer: []u8) Writer {
        assert(buffer.len > 0);

        const result = Writer{ .buffer = buffer };

        assert(result.len == 0);

        return result;
    }

    pub fn reset(writer: *Writer) void {
        writer.len = 0;
        writer.overflow = false;

        assert(writer.len == 0);
    }

    pub fn written(writer: *const Writer) Error![]const u8 {
        if (writer.overflow) {
            return Error.Overflow;
        }

        return writer.buffer[0..writer.len];
    }

    pub fn put_u8(writer: *Writer, value: u8) void {
        writer.tag(.uint8);
        writer.raw_u8(value);
    }

    pub fn put_u32(writer: *Writer, value: u32) void {
        writer.tag(.uint32);
        writer.raw_u32(value);
    }

    pub fn put_boolean(writer: *Writer, value: bool) void {
        writer.tag(if (value) .boolean_true else .boolean_false);
    }

    pub fn put_string(writer: *Writer, value: ?[]const u8) void {
        if (value) |string| assert(string.len <= std.math.maxInt(u32));

        const text = value orelse {
            writer.tag(.string_null);

            return;
        };

        writer.tag(.string);
        writer.bytes(text);
        writer.raw_u8(0);
    }

    pub fn put_arbitrary(writer: *Writer, value: []const u8) void {
        assert(value.len <= std.math.maxInt(u32));

        writer.tag(.arbitrary);
        writer.raw_u32(@intCast(value.len));
        writer.bytes(value);
    }

    pub fn put_cvolume(writer: *Writer, channels: u8, level: u32) void {
        assert(channels > 0);
        assert(channels <= channels_max);
        assert(level <= std.math.maxInt(i32));

        writer.tag(.cvolume);
        writer.raw_u8(channels);

        var index: u8 = 0;

        while (index < channels) : (index += 1) {
            writer.raw_u32(level);
        }
    }

    pub fn put_sample_spec(writer: *Writer, spec: SampleSpec) void {
        assert(spec.channels > 0);
        assert(spec.channels <= channels_max);

        writer.tag(.sample_spec);
        writer.raw_u8(spec.format);
        writer.raw_u8(spec.channels);
        writer.raw_u32(spec.rate);
    }

    pub fn put_channel_map(writer: *Writer, positions: []const u8) void {
        assert(positions.len > 0);
        assert(positions.len <= channels_max);

        writer.tag(.channel_map);
        writer.raw_u8(@intCast(positions.len));

        for (positions) |position| {
            writer.raw_u8(position);
        }
    }

    pub fn put_proplist(writer: *Writer, entries: []const Property) void {
        assert(entries.len <= proplist_entries_max);

        writer.tag(.proplist);

        for (entries) |entry| {
            assert(entry.key.len > 0);

            writer.put_string(entry.key);
            writer.put_u32(@intCast(entry.value.len + 1));
            writer.put_arbitrary_terminated(entry.value);
        }

        writer.put_string(null);
    }

    fn put_arbitrary_terminated(writer: *Writer, value: []const u8) void {
        assert(std.mem.findScalar(u8, value, 0) == null);

        writer.tag(.arbitrary);
        writer.raw_u32(@intCast(value.len + 1));
        writer.bytes(value);
        writer.raw_u8(0);
    }

    fn tag(writer: *Writer, value: Tag) void {
        writer.raw_u8(@backingInt(value));
    }

    fn raw_u8(writer: *Writer, value: u8) void {
        if (writer.len + 1 > writer.buffer.len) {
            writer.overflow = true;

            return;
        }

        writer.buffer[writer.len] = value;
        writer.len += 1;
    }

    fn raw_u32(writer: *Writer, value: u32) void {
        if (writer.len + 4 > writer.buffer.len) {
            writer.overflow = true;

            return;
        }

        std.mem.writeInt(u32, writer.buffer[writer.len..][0..4], value, .big);

        writer.len += 4;
    }

    fn bytes(writer: *Writer, value: []const u8) void {
        assert(value.len <= std.math.maxInt(u32));

        if (writer.len + value.len > writer.buffer.len) {
            writer.overflow = true;

            return;
        }

        @memcpy(writer.buffer[writer.len..][0..value.len], value);

        writer.len += value.len;
    }
};

pub const Cvolume = struct {
    channels: u8,
    level: u32,
};

pub const SampleSpec = struct {
    channels: u8,
    format: u8,
    rate: u32,
};

pub const Property = struct {
    key: []const u8,
    value: []const u8,
};

const Container = enum {
    none,
    format_info,
    proplist,
};

const Frame = struct {
    container: Container,
    entries: u32,
    values: u8,

    fn init(container: Container) Frame {
        assert(container != .none);

        const result = Frame{
            .container = container,
            .entries = 0,
            .values = if (container == .format_info) 2 else 0,
        };

        assert(result.values <= 2);

        return result;
    }
};

pub const Reader = struct {
    buffer: []const u8,
    offset: usize = 0,

    pub fn init(buffer: []const u8) Reader {
        assert(buffer.len <= std.math.maxInt(u32));

        const result = Reader{ .buffer = buffer };

        assert(result.offset == 0);

        return result;
    }

    pub fn is_empty(reader: *const Reader) bool {
        return reader.offset >= reader.buffer.len;
    }

    pub fn peek(reader: *const Reader) Error!Tag {
        if (reader.offset >= reader.buffer.len) {
            return Error.Truncated;
        }

        return std.enums.fromInt(Tag, reader.buffer[reader.offset]) orelse Error.Unexpected;
    }

    pub fn read_u8(reader: *Reader) Error!u8 {
        try reader.expect(.uint8);

        return try reader.raw_u8();
    }

    pub fn read_u32(reader: *Reader) Error!u32 {
        try reader.expect(.uint32);

        return try reader.raw_u32();
    }

    pub fn read_boolean(reader: *Reader) Error!bool {
        const found = try reader.peek();

        if (found == .boolean_true) {
            reader.offset += 1;

            return true;
        }

        if (found == .boolean_false) {
            reader.offset += 1;

            return false;
        }

        return Error.Unexpected;
    }

    pub fn read_string(reader: *Reader) Error!?[]const u8 {
        const found = try reader.peek();

        if (found == .string_null) {
            reader.offset += 1;

            return null;
        }

        if (found != .string) {
            return Error.Unexpected;
        }

        reader.offset += 1;

        const start = reader.offset;

        const end = std.mem.findScalarPos(u8, reader.buffer, start, 0) orelse {
            return Error.Truncated;
        };

        reader.offset = end + 1;

        return reader.buffer[start..end];
    }

    pub fn read_cvolume(reader: *Reader) Error!Cvolume {
        try reader.expect(.cvolume);

        const channels = try reader.raw_u8();

        if (channels == 0) {
            return Error.Unexpected;
        }

        if (channels > channels_max) {
            return Error.Unexpected;
        }

        var highest: u32 = 0;
        var index: u8 = 0;

        while (index < channels) : (index += 1) {
            const level = try reader.raw_u32();

            highest = @max(highest, level);
        }

        return Cvolume{ .channels = channels, .level = highest };
    }

    pub fn read_sample_spec(reader: *Reader) Error!SampleSpec {
        try reader.expect(.sample_spec);

        const format = try reader.raw_u8();
        const channels = try reader.raw_u8();
        const rate = try reader.raw_u32();

        if (channels == 0) {
            return Error.Unexpected;
        }

        return SampleSpec{ .channels = channels, .format = format, .rate = rate };
    }

    pub fn skip(reader: *Reader) Error!void {
        var frames: [nesting_max]Frame = undefined;
        var depth: u32 = 0;
        var steps: usize = 0;

        const steps_max = 2 * reader.buffer.len + 2;

        var opened = try reader.skip_tag(depth);

        while (steps < steps_max) : (steps += 1) {
            if (opened != .none) {
                assert(depth < nesting_max);

                frames[depth] = Frame.init(opened);
                depth += 1;
            }

            if (depth == 0) {
                return;
            }

            if (try reader.skip_frame_next(&frames[depth - 1])) {
                opened = try reader.skip_tag(depth);
            } else {
                opened = .none;
                depth -= 1;
            }
        }

        return Error.Unexpected;
    }

    fn skip_tag(reader: *Reader, depth: u32) Error!Container {
        if (depth >= nesting_max) {
            return Error.Unexpected;
        }

        const found = try reader.peek();

        reader.offset += 1;

        switch (found) {
            .boolean_false, .boolean_true, .string_null, .invalid => {},
            .uint8 => try reader.advance(1),
            .uint32, .volume => try reader.advance(4),
            .uint64, .int64, .usec, .timeval => try reader.advance(8),
            .sample_spec => try reader.advance(6),
            .string => try reader.skip_string(),
            .arbitrary => try reader.skip_arbitrary(),
            .channel_map => try reader.skip_counted(1),
            .cvolume => try reader.skip_counted(4),
            .proplist => return .proplist,
            .format_info => return .format_info,
        }

        return .none;
    }

    fn skip_frame_next(reader: *Reader, frame: *Frame) Error!bool {
        assert(frame.container != .none);
        assert(frame.entries <= proplist_entries_max);

        if (frame.values == 0) {
            switch (frame.container) {
                .none => unreachable,
                .format_info => return false,
                .proplist => {
                    if (frame.entries == proplist_entries_max) {
                        return Error.Unexpected;
                    }

                    const key = try reader.read_string();

                    if (key == null) {
                        return false;
                    }

                    frame.entries += 1;
                    frame.values = 2;
                },
            }
        }

        assert(frame.values > 0);

        frame.values -= 1;

        return true;
    }

    fn skip_string(reader: *Reader) Error!void {
        const end = std.mem.findScalarPos(u8, reader.buffer, reader.offset, 0) orelse {
            return Error.Truncated;
        };

        reader.offset = end + 1;
    }

    fn skip_arbitrary(reader: *Reader) Error!void {
        const length = try reader.raw_u32();

        try reader.advance(length);
    }

    fn skip_counted(reader: *Reader, stride: u32) Error!void {
        assert(stride > 0);
        assert(stride <= 4);

        const count = try reader.raw_u8();

        try reader.advance(@as(usize, count) * stride);
    }

    fn expect(reader: *Reader, wanted: Tag) Error!void {
        const found = try reader.peek();

        if (found != wanted) {
            return Error.Unexpected;
        }

        reader.offset += 1;
    }

    fn advance(reader: *Reader, count: usize) Error!void {
        assert(reader.offset <= reader.buffer.len);

        if (count > reader.buffer.len - reader.offset) {
            return Error.Truncated;
        }

        reader.offset += count;
    }

    fn raw_u8(reader: *Reader) Error!u8 {
        if (reader.offset + 1 > reader.buffer.len) {
            return Error.Truncated;
        }

        const result = reader.buffer[reader.offset];

        reader.offset += 1;

        return result;
    }

    fn raw_u32(reader: *Reader) Error!u32 {
        if (reader.offset + 4 > reader.buffer.len) {
            return Error.Truncated;
        }

        const result = std.mem.readInt(u32, reader.buffer[reader.offset..][0..4], .big);

        reader.offset += 4;

        return result;
    }
};

const testing = std.testing;

test "scalars round trip through the writer and the reader" {
    var storage: [64]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_u32(0x01020304);
    writer.put_u8(0x7f);
    writer.put_boolean(true);
    writer.put_boolean(false);

    var reader = Reader.init(try writer.written());

    try testing.expectEqual(@as(u32, 0x01020304), try reader.read_u32());
    try testing.expectEqual(@as(u8, 0x7f), try reader.read_u8());
    try testing.expect(try reader.read_boolean());
    try testing.expect(!try reader.read_boolean());
    try testing.expect(reader.is_empty());
}

test "a sample spec is its tag, the format, the channels, and a big endian rate" {
    var storage: [16]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_sample_spec(.{ .channels = 2, .format = 5, .rate = 48000 });

    const bytes = try writer.written();

    try testing.expectEqualSlices(u8, &.{ 'a', 5, 2, 0x00, 0x00, 0xbb, 0x80 }, bytes);

    var reader = Reader.init(bytes);
    const spec = try reader.read_sample_spec();

    try testing.expectEqual(@as(u8, 5), spec.format);
    try testing.expectEqual(@as(u8, 2), spec.channels);
    try testing.expectEqual(@as(u32, 48000), spec.rate);
    try testing.expect(reader.is_empty());
}

test "a channel map is its tag, a count, and one position per channel" {
    var storage: [16]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_channel_map(&.{ 1, 2 });

    const bytes = try writer.written();

    try testing.expectEqualSlices(u8, &.{ 'm', 2, 1, 2 }, bytes);

    var reader = Reader.init(bytes);

    try reader.skip();
    try testing.expect(reader.is_empty());
}

test "unsigned values are written big endian" {
    var storage: [8]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_u32(0x01020304);

    const bytes = try writer.written();

    try testing.expectEqualSlices(u8, &.{ 'L', 0x01, 0x02, 0x03, 0x04 }, bytes);
}

test "strings round trip and distinguish absence from emptiness" {
    var storage: [64]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_string("sink-name");
    writer.put_string(null);
    writer.put_string("");

    var reader = Reader.init(try writer.written());

    try testing.expectEqualStrings("sink-name", (try reader.read_string()).?);
    try testing.expect((try reader.read_string()) == null);
    try testing.expectEqualStrings("", (try reader.read_string()).?);
    try testing.expect(reader.is_empty());
}

test "an arbitrary block carries its own length" {
    var storage: [64]u8 = undefined;
    var writer = Writer.init(&storage);

    const payload = [_]u8{ 1, 2, 3, 0, 5 };

    writer.put_arbitrary(&payload);

    var reader = Reader.init(try writer.written());

    try reader.skip();
    try testing.expect(reader.is_empty());
}

test "a channel volume reports the loudest channel" {
    var storage: [64]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_cvolume(2, 0x8000);

    var reader = Reader.init(try writer.written());

    const volume = try reader.read_cvolume();

    try testing.expectEqual(@as(u8, 2), volume.channels);
    try testing.expectEqual(@as(u32, 0x8000), volume.level);
    try testing.expect(reader.is_empty());
}

test "a proplist is skipped whole, including its terminator" {
    var storage: [128]u8 = undefined;
    var writer = Writer.init(&storage);

    const entries = [_]Property{
        .{ .key = "application.name", .value = "mantra" },
        .{ .key = "media.role", .value = "music" },
    };

    writer.put_proplist(&entries);
    writer.put_u32(7);

    var reader = Reader.init(try writer.written());

    try reader.skip();

    try testing.expectEqual(@as(u32, 7), try reader.read_u32());
    try testing.expect(reader.is_empty());
}

test "an empty proplist is skipped whole" {
    var storage: [32]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_proplist(&.{});
    writer.put_u8(3);

    var reader = Reader.init(try writer.written());

    try reader.skip();

    try testing.expectEqual(@as(u8, 3), try reader.read_u8());
}

test "a format info carrying a proplist is skipped whole" {
    const bytes = [_]u8{
        'f',
        'B',
        0x01,
        'P',
        't',
        'k',
        0,
        'L',
        0,
        0,
        0,
        1,
        'x',
        0,
        0,
        0,
        1,
        0xAA,
        'N',
        'L',
        0,
        0,
        0,
        7,
    };

    var reader = Reader.init(&bytes);

    try reader.skip();

    try testing.expectEqual(@as(u32, 7), try reader.read_u32());
    try testing.expect(reader.is_empty());
}

test "format infos nest up to the nesting bound and no further" {
    const depth_deepest = nesting_max - 2;

    var storage: [64]u8 = undefined;
    var length: usize = 0;
    var level: u32 = 0;

    while (level < depth_deepest) : (level += 1) {
        storage[length] = 'f';
        length += 1;
    }

    storage[length..][0..5].* = .{ 'f', 'B', 1, 'B', 2 };
    length += 5;
    level = 0;

    while (level < depth_deepest) : (level += 1) {
        storage[length..][0..2].* = .{ 'B', 3 };
        length += 2;
    }

    storage[length..][0..5].* = .{ 'L', 0, 0, 0, 7 };
    length += 5;

    var accepted = Reader.init(storage[0..length]);

    try accepted.skip();

    try testing.expectEqual(@as(u32, 7), try accepted.read_u32());

    const nested: [nesting_max + 1]u8 = @splat('f');

    var refused = Reader.init(&nested);

    try testing.expectError(Error.Unexpected, refused.skip());
}

test "a proplist key with no values is reported as truncated" {
    const bytes = [_]u8{ 'P', 't', 'k', 0 };

    var reader = Reader.init(&bytes);

    try testing.expectError(Error.Truncated, reader.skip());
}

test "every skippable tag advances by its own width" {
    var storage: [128]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_u8(1);
    writer.put_u32(2);
    writer.put_boolean(true);
    writer.put_string("x");
    writer.put_cvolume(4, 9);
    writer.put_arbitrary(&.{ 7, 7, 7 });
    writer.put_u32(0xdeadbeef);

    var reader = Reader.init(try writer.written());
    var index: u32 = 0;

    while (index < 6) : (index += 1) {
        try reader.skip();
    }

    try testing.expectEqual(@as(u32, 0xdeadbeef), try reader.read_u32());
    try testing.expect(reader.is_empty());
}

test "a mismatched tag is reported rather than silently consumed" {
    var storage: [16]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_string("text");

    var reader = Reader.init(try writer.written());

    try testing.expectError(Error.Unexpected, reader.read_u32());
}

test "a truncated payload is reported" {
    const bytes = [_]u8{ 'L', 0x00, 0x01 };

    var reader = Reader.init(&bytes);

    try testing.expectError(Error.Truncated, reader.read_u32());
}

test "an unknown tag byte is reported" {
    const bytes = [_]u8{0xAA};

    var reader = Reader.init(&bytes);

    try testing.expectError(Error.Unexpected, reader.skip());
}

test "a writer that runs out of room reports the overflow instead of truncating" {
    var storage: [4]u8 = undefined;
    var writer = Writer.init(&storage);

    writer.put_string("far too long for the buffer");

    try testing.expectError(Error.Overflow, writer.written());

    writer.reset();
    writer.put_u8(1);

    const bytes = try writer.written();

    try testing.expectEqual(@as(usize, 2), bytes.len);
}
