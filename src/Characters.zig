//! What CommonMark 0.31.2 reads characters by: the classes emphasis is read by, the references
//! to characters (`&amp;`, `&#38;`) and backslash escapes it decodes, and the matching of link
//! labels, case folded.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tables = @import("tables.zig");

/// What a character is to a delimiter run of emphasis beside it: CommonMark's Unicode whitespace,
/// its Unicode punctuation, or any other character.
pub const Class = enum { whitespace, punctuation, other };

/// The class of the character before `at` in `text`; the start of the text is whitespace.
pub fn before(text: []const u8, at: usize) Class {
    if (at == 0) return .whitespace;
    var start = at - 1;
    while (start > 0 and at - start < 4 and text[start] & 0xC0 == 0x80) start -= 1;
    return classOfSequence(text[start..at]);
}

/// The class of the character at `at` in `text`; the end of the text is whitespace.
pub fn after(text: []const u8, at: usize) Class {
    if (at >= text.len) return .whitespace;
    const len = std.unicode.utf8ByteSequenceLength(text[at]) catch return .other;
    if (at + len > text.len) return .other;
    return classOfSequence(text[at .. at + len]);
}

/// The class of the character `bytes`, one UTF-8 sequence; bytes that are none are other.
fn classOfSequence(bytes: []const u8) Class {
    const cp = std.unicode.utf8Decode(bytes) catch return .other;
    return classOf(cp);
}

/// The class of the character `cp`.
pub fn classOf(cp: u21) Class {
    if (isWhitespace(cp)) return .whitespace;
    if (isPunctuation(cp)) return .punctuation;
    return .other;
}

/// CommonMark's Unicode whitespace: a tab, a line feed, a form feed, a carriage return, or a
/// character of the general category Zs.
pub fn isWhitespace(cp: u21) bool {
    return switch (cp) {
        '\t', '\n', 0x0C, '\r' => true,
        else => inRanges(&tables.whitespace, cp),
    };
}

/// CommonMark's Unicode punctuation: a character of the general categories P and S.
pub fn isPunctuation(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isPunctuation(@intCast(cp));
    return inRanges(&tables.punctuation, cp);
}

fn inRanges(ranges: []const [2]u21, cp: u21) bool {
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (cp < ranges[mid][0]) {
            high = mid;
        } else if (cp > ranges[mid][1]) {
            low = mid + 1;
        } else return true;
    }
    return false;
}

/// A reference to a character `reference` read: how many bytes it takes, `&` to `;`, and the
/// characters it stands for.
pub const Reference = struct { len: usize, text: []const u8 };

/// A reference to a character at the start of `text`, `&` first, as CommonMark decodes it: an
/// entity of HTML's by its name, or a number, decimal or hexadecimal, of a character, where 0, a
/// surrogate and what is beyond Unicode are U+FFFD. Its length, and its text, which may be in
/// `buf`. Null where `text` starts none.
pub fn reference(text: []const u8, buf: *[4]u8) ?Reference {
    if (text.len < 3 or text[0] != '&') return null;
    if (text[1] == '#') {
        const hex = text[2] == 'x' or text[2] == 'X';
        const digits_at: usize = if (hex) 3 else 2;
        const most: usize = if (hex) 6 else 7;
        var end = digits_at;
        while (end < text.len and end - digits_at < most and
            (if (hex) std.ascii.isHex(text[end]) else std.ascii.isDigit(text[end]))) end += 1;
        if (end == digits_at or end >= text.len or text[end] != ';') return null;
        const value = std.fmt.parseInt(u32, text[digits_at..end], if (hex) 16 else 10) catch unreachable;
        const cp: u21 = if (value == 0 or value > 0x10FFFF or (value >= 0xD800 and value <= 0xDFFF))
            0xFFFD
        else
            @intCast(value);
        const len = std.unicode.utf8Encode(cp, buf) catch unreachable;
        return .{ .len = end + 1, .text = buf[0..len] };
    }
    var end: usize = 1;
    while (end < text.len and end < 40 and std.ascii.isAlphanumeric(text[end])) end += 1;
    if (end == 1 or end >= text.len or text[end] != ';') return null;
    return .{ .len = end + 1, .text = entity(text[1..end]) orelse return null };
}

/// The characters of HTML's named reference `name`, without its `&` and `;`.
pub fn entity(name: []const u8) ?[]const u8 {
    var low: usize = 0;
    var high = tables.entities.len;
    while (low < high) {
        const mid = (low + high) / 2;
        switch (std.mem.order(u8, name, tables.entities[mid][0])) {
            .lt => high = mid,
            .gt => low = mid + 1,
            .eq => return tables.entities[mid][1],
        }
    }
    return null;
}

/// `text` with its backslash escapes and references to characters decoded, in `arena` where it
/// changes.
pub fn unescape(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, text, "\\&") == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\\' and i + 1 < text.len and std.ascii.isPunctuation(text[i + 1])) {
            try out.append(arena, text[i + 1]);
            i += 2;
            continue;
        }
        var buf: [4]u8 = undefined;
        if (reference(text[i..], &buf)) |ref| {
            try out.appendSlice(arena, ref.text);
            i += ref.len;
            continue;
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return out.items;
}

/// A link label as labels are matched: without the whitespace around it, each run of whitespace
/// within it a space, and case folded. Allocated in `arena`.
pub fn normalizeLabel(arena: Allocator, label: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, label.len);
    var space = false;
    var i: usize = 0;
    while (i < label.len) {
        const len = std.unicode.utf8ByteSequenceLength(label[i]) catch 1;
        const bytes = label[i..@min(i + len, label.len)];
        i += bytes.len;
        const cp = std.unicode.utf8Decode(bytes) catch {
            try out.appendSlice(arena, bytes);
            continue;
        };
        if (isWhitespace(cp)) {
            space = out.items.len > 0;
            continue;
        }
        if (space) try out.append(arena, ' ');
        space = false;
        if (fold(cp)) |folded| try out.appendSlice(arena, folded) else try out.appendSlice(arena, bytes);
    }
    return out.items;
}

/// The full case folding of `cp`, where it has one.
fn fold(cp: u21) ?[]const u8 {
    var low: usize = 0;
    var high = tables.case_folding.len;
    while (low < high) {
        const mid = (low + high) / 2;
        const at = tables.case_folding[mid][0];
        if (cp < at) {
            high = mid;
        } else if (cp > at) {
            low = mid + 1;
        } else return tables.case_folding[mid][1];
    }
    return null;
}

test "classes" {
    try std.testing.expectEqual(Class.punctuation, after("€", 0));
    try std.testing.expectEqual(Class.whitespace, after("\u{3000}", 0));
    try std.testing.expectEqual(Class.other, after("\u{0E01}", 0));
    try std.testing.expectEqual(Class.punctuation, before("a!", 2));
    try std.testing.expectEqual(Class.whitespace, before("a", 0));
    try std.testing.expectEqual(Class.whitespace, classOf(0xA0));
    try std.testing.expectEqual(Class.punctuation, classOf('+'));
    try std.testing.expectEqual(Class.other, classOf('7'));
}

test "references" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("\u{C6}", reference("&AElig;", &buf).?.text);
    try std.testing.expectEqualStrings("\u{2232}", reference("&ClockwiseContourIntegral;", &buf).?.text);
    try std.testing.expectEqualStrings("\u{FFFD}", reference("&#0;", &buf).?.text);
    try std.testing.expect(reference("&MadeUpEntity;", &buf) == null);
    try std.testing.expect(reference("&#87654321;", &buf) == null);
}

test "labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("ss", try normalizeLabel(arena.allocator(), "ẞ"));
    try std.testing.expectEqualStrings("foo bar", try normalizeLabel(arena.allocator(), "  Foo \n\t BAR "));
    try std.testing.expectEqualStrings("αγω", try normalizeLabel(arena.allocator(), "ΑΓΩ"));
}
