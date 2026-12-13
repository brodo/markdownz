//! The inlines of a paragraph, a heading or a table's cell, read as CommonMark 0.31.2 reads them
//! (its appendix, "Processing emphasis", for the delimiters and the brackets of links), with the
//! text struck through and the bare addresses of GitHub's extensions as cmark-gfm reads them, and
//! markdownz's own highlight, emoji shortcodes and underline where its options ask for them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Parser = @import("Parser.zig");
const Blocks = @import("Blocks.zig");
const Characters = @import("Characters.zig");
const Section = Parser.Node.Section;
const Source = Parser.Source;

/// A link reference definition, its destination and its title decoded.
pub const Definition = struct { url: []const u8, title: []const u8 };

/// The link reference definitions of a text, by their labels normalized; the first of a label is
/// the one that counts.
pub const Definitions = std.StringHashMapUnmanaged(Definition);

/// Where the bytes of a text are in the buffer `Parser.parse` read: those from `at` on follow
/// each other from `source` on, up to the next segment's `at`.
pub const Segment = struct { at: usize, source: usize };

pub const Context = struct {
    definitions: *const Definitions,
    options: Parser.Options,
};

/// The sections of `text`, allocated in `arena`; `segments`, the first at 0, say where its bytes
/// are in the buffer read, for the sources of the sections.
pub fn parse(
    arena: Allocator,
    text: []const u8,
    segments: []const Segment,
    context: Context,
) Allocator.Error![]Section {
    var p: Inlines = .{ .arena = arena, .src = text, .context = context };
    var i: usize = 0;
    const options = context.options;
    while (i < text.len) {
        i = switch (text[i]) {
            0 => try p.decoded(i, 1, "\u{FFFD}"),
            '\n' => try p.lineBreak(i),
            '\\' => try p.backslash(i),
            '`' => try p.codeSpan(i),
            '*', '_', '~' => try p.delimiterRun(i),
            '=' => if (options.highlight_extension) try p.delimiterRun(i) else p.literal(i, 1),
            '[' => try p.openBracket(i, false),
            '!' => if (i + 1 < text.len and text[i + 1] == '[') try p.openBracket(i, true) else p.literal(i, 1),
            ']' => try p.closeBracket(i),
            '<' => try p.angle(i),
            '&' => try p.reference(i),
            ':' => try p.colon(i),
            'w' => try p.www(i),
            else => p.literal(i, 1),
        };
    }
    try p.flush(text.len);
    try p.processEmphasis(0);
    try p.emails();
    return p.build(segments);
}

const Style = enum { italic, bold, underline, strike, highlight };

const Node = struct {
    kind: enum { text, code, html, emoji, hard_break, soft_break, delimiter, open, close, link_open, link_close },
    /// A text's, a code span's, HTML's or an emoji's name; a link's destination.
    text: []const u8 = "",
    /// Where it is in the text read; a delimiter run's start moves on as a closer is used.
    start: usize,
    end: usize,
    style: Style = .italic,
    next: ?u32 = null,
    prev: ?u32 = null,
    // A delimiter run's: its character, how many are left of it and how many it had, and whether
    // it can open or close emphasis and is still on the stack.
    char: u8 = 0,
    count: usize = 0,
    length: usize = 0,
    can_open: bool = false,
    can_close: bool = false,
    active: bool = false,
    // A link's or an image's.
    title: []const u8 = "",
    image: bool = false,
};

/// A `[` or `![` that may open a link: its node, the delimiters below it, whether a link may
/// still close it, and whether another bracket was opened after it.
const Bracket = struct {
    node: u32,
    delimiters: usize,
    image: bool,
    active: bool = true,
    bracket_after: bool = false,
};

const Inlines = struct {
    arena: Allocator,
    src: []const u8,
    context: Context,
    nodes: std.ArrayList(Node) = .empty,
    first: ?u32 = null,
    last: ?u32 = null,
    delimiters: std.ArrayList(u32) = .empty,
    brackets: std.ArrayList(Bracket) = .empty,
    /// Where the text read and not yet a node starts, which runs up to where the reading is.
    pending: ?usize = null,

    fn n(p: *Inlines, id: u32) *Node {
        return &p.nodes.items[id];
    }

    /// Whether `bytes` are bytes of the text read.
    fn holds(p: *Inlines, bytes: []const u8) bool {
        const at = @intFromPtr(bytes.ptr);
        const start = @intFromPtr(p.src.ptr);
        return at >= start and at + bytes.len <= start + p.src.len;
    }

    /// Makes the text pending up to `end` a node.
    fn flush(p: *Inlines, end: usize) Allocator.Error!void {
        const start = p.pending orelse return;
        p.pending = null;
        if (end == start) return;
        _ = try p.appendNode(.{ .kind = .text, .text = p.src[start..end], .start = start, .end = end });
    }

    /// Appends `node`, the text pending before it.
    fn append(p: *Inlines, node: Node) Allocator.Error!u32 {
        try p.flush(node.start);
        return p.appendNode(node);
    }

    fn appendNode(p: *Inlines, node: Node) Allocator.Error!u32 {
        const id: u32 = @intCast(p.nodes.items.len);
        var with = node;
        with.prev = p.last;
        with.next = null;
        try p.nodes.append(p.arena, with);
        if (p.last) |last| p.n(last).next = id else p.first = id;
        p.last = id;
        return id;
    }

    fn insertAfter(p: *Inlines, at: u32, node: Node) Allocator.Error!u32 {
        const id: u32 = @intCast(p.nodes.items.len);
        var with = node;
        with.prev = at;
        with.next = p.n(at).next;
        try p.nodes.append(p.arena, with);
        if (with.next) |next| p.n(next).prev = id else p.last = id;
        p.n(at).next = id;
        return id;
    }

    fn insertBefore(p: *Inlines, at: u32, node: Node) Allocator.Error!void {
        if (p.n(at).prev) |prev| {
            _ = try p.insertAfter(prev, node);
            return;
        }
        const id: u32 = @intCast(p.nodes.items.len);
        var with = node;
        with.prev = null;
        with.next = at;
        try p.nodes.append(p.arena, with);
        p.n(at).prev = id;
        p.first = id;
    }

    fn literal(p: *Inlines, i: usize, len: usize) usize {
        if (p.pending == null) p.pending = i;
        return i + len;
    }

    /// A text of its own for the `len` bytes at `i`, which read as `text`.
    fn decoded(p: *Inlines, i: usize, len: usize, text: []const u8) Allocator.Error!usize {
        _ = try p.append(.{ .kind = .text, .text = text, .start = i, .end = i + len });
        return i + len;
    }

    fn skipSpaces(p: *Inlines, from: usize) usize {
        var i = from;
        while (i < p.src.len and (p.src[i] == ' ' or p.src[i] == '\t')) i += 1;
        return i;
    }

    /// A line's end: a hard break after two spaces or more, else a soft one; the spaces around it
    /// are dropped.
    fn lineBreak(p: *Inlines, i: usize) Allocator.Error!usize {
        var end = i;
        var spaces: usize = 0;
        if (p.pending) |start| {
            while (end > start and p.src[end - 1] == ' ') {
                end -= 1;
                spaces += 1;
            }
            while (end > start and p.src[end - 1] == '\t') end -= 1;
        }
        try p.flush(end);
        _ = try p.appendNode(.{ .kind = if (spaces >= 2) .hard_break else .soft_break, .start = end, .end = i + 1 });
        return p.skipSpaces(i + 1);
    }

    fn backslash(p: *Inlines, i: usize) Allocator.Error!usize {
        if (i + 1 < p.src.len and p.src[i + 1] == '\n') {
            _ = try p.append(.{ .kind = .hard_break, .start = i, .end = i + 2 });
            return p.skipSpaces(i + 2);
        }
        if (i + 1 < p.src.len and std.ascii.isPunctuation(p.src[i + 1])) return p.decoded(i, 2, p.src[i + 1 .. i + 2]);
        return p.literal(i, 1);
    }

    /// A code span: its line endings spaces, and one space taken from each side where both have
    /// one and it is not all spaces.
    fn codeSpan(p: *Inlines, i: usize) Allocator.Error!usize {
        const len = runLength(p.src, i);
        var at = i + len;
        while (std.mem.findScalar(u8, p.src[at..], '`')) |found| {
            const close = at + found;
            const close_len = runLength(p.src, close);
            if (close_len == len) {
                var code = p.src[i + len .. close];
                if (std.mem.findScalar(u8, code, '\n') != null) {
                    const copy = try p.arena.dupe(u8, code);
                    std.mem.replaceScalar(u8, copy, '\n', ' ');
                    code = copy;
                }
                if (code.len >= 2 and code[0] == ' ' and code[code.len - 1] == ' ' and
                    std.mem.findNone(u8, code, " ") != null) code = code[1 .. code.len - 1];
                _ = try p.append(.{ .kind = .code, .text = code, .start = i, .end = close + len });
                return close + len;
            }
            at = close + close_len;
        }
        return p.literal(i, len);
    }

    fn delimiterRun(p: *Inlines, i: usize) Allocator.Error!usize {
        const c = p.src[i];
        const len = runLength(p.src, i);
        // GitHub strikes through text between one tilde or two, and markdownz highlights text
        // between two equals signs.
        if ((c == '~' and len > 2) or (c == '=' and len != 2)) return p.literal(i, len);
        const before = Characters.before(p.src, i);
        const after = Characters.after(p.src, i + len);
        const left = after != .whitespace and
            (after != .punctuation or before == .whitespace or before == .punctuation);
        const right = before != .whitespace and
            (before != .punctuation or after == .whitespace or after == .punctuation);
        const can_open = if (c == '_') left and (!right or before == .punctuation) else left;
        const can_close = if (c == '_') right and (!left or after == .punctuation) else right;
        if (!can_open and !can_close) return p.literal(i, len);
        const id = try p.append(.{
            .kind = .delimiter,
            .start = i,
            .end = i + len,
            .char = c,
            .count = len,
            .length = len,
            .can_open = can_open,
            .can_close = can_close,
            .active = true,
        });
        try p.delimiters.append(p.arena, id);
        return i + len;
    }

    fn openBracket(p: *Inlines, i: usize, image: bool) Allocator.Error!usize {
        const len: usize = if (image) 2 else 1;
        const id = try p.append(.{ .kind = .text, .text = p.src[i .. i + len], .start = i, .end = i + len });
        if (p.brackets.items.len > 0) p.brackets.items[p.brackets.items.len - 1].bracket_after = true;
        try p.brackets.append(p.arena, .{ .node = id, .delimiters = p.delimiters.items.len, .image = image });
        return i + len;
    }

    fn closeBracket(p: *Inlines, i: usize) Allocator.Error!usize {
        const opener = p.brackets.pop() orelse return p.literal(i, 1);
        if (!opener.active) return p.literal(i, 1);
        const found = if (try p.inlineLink(i + 1)) |inline_target| inline_target else try p.referenceLink(opener, i);
        const target = found orelse return p.literal(i, 1);
        try p.flush(i);
        try p.processEmphasis(opener.delimiters);
        const open = p.n(opener.node);
        open.kind = .link_open;
        open.text = target.url;
        open.title = target.title;
        open.image = opener.image;
        _ = try p.appendNode(.{ .kind = .link_close, .start = i, .end = target.end });
        if (!opener.image) for (p.brackets.items) |*earlier| {
            if (!earlier.image) earlier.active = false;
        };
        return target.end;
    }

    const Target = struct { url: []const u8, title: []const u8, end: usize };

    /// The destination and title of an inline link, `(…)` at `at`.
    fn inlineLink(p: *Inlines, at: usize) Allocator.Error!?Target {
        const s = p.src;
        if (at >= s.len or s[at] != '(') return null;
        const strict = p.context.options.mode == .strict;
        var i = skipWhitespace(s, at + 1);
        if (strict and i != at + 1) return null;
        var raw: []const u8 = "";
        if (i < s.len and s[i] == '<') {
            var j = i + 1;
            while (j < s.len and s[j] != '>') : (j += 1) {
                if (s[j] == '\n' or s[j] == '<') return null;
                if (s[j] == '\\' and j + 1 < s.len and std.ascii.isPunctuation(s[j + 1])) j += 1;
            }
            if (j >= s.len) return null;
            raw = s[i + 1 .. j];
            i = j + 1;
        } else {
            var j = i;
            var depth: usize = 0;
            while (j < s.len) : (j += 1) {
                const c = s[j];
                if (c == '\\' and j + 1 < s.len and std.ascii.isPunctuation(s[j + 1])) {
                    j += 1;
                } else if (c == '(') {
                    depth += 1;
                    if (depth > 32) return null;
                } else if (c == ')') {
                    if (depth == 0) break;
                    depth -= 1;
                } else if (c <= ' ' or c == 0x7F) break;
            }
            if (depth != 0) return null;
            raw = s[i..j];
            i = j;
        }
        var after = skipWhitespace(s, i);
        var title: []const u8 = "";
        if (after > i and after < s.len and (s[after] == '"' or s[after] == '\'' or s[after] == '(')) {
            const close: u8 = if (s[after] == '(') ')' else s[after];
            var j = after + 1;
            while (j < s.len and s[j] != close) : (j += 1) {
                if (close == ')' and s[j] == '(') return null;
                if (s[j] == '\\' and j + 1 < s.len and std.ascii.isPunctuation(s[j + 1])) j += 1;
            }
            if (j >= s.len) return null;
            title = try Characters.unescape(p.arena, s[after + 1 .. j]);
            i = j + 1;
            after = skipWhitespace(s, i);
        }
        if (after >= s.len or s[after] != ')') return null;
        if (strict and after != i) return null;
        return .{ .url = try Characters.unescape(p.arena, raw), .title = title, .end = after + 1 };
    }

    /// A link by reference closed at `close`: full, `[text][label]`, collapsed, `[text][]`, or a
    /// shortcut, `[text]`, where a definition has its label.
    fn referenceLink(p: *Inlines, opener: Bracket, close: usize) Allocator.Error!?Target {
        const text_start = p.n(opener.node).end;
        var label = p.src[text_start..close];
        var end = close + 1;
        if (linkLabel(p.src, end)) |found| {
            end = found.end;
            if (found.text.len > 0) {
                label = found.text;
            } else if (opener.bracket_after) return null;
        } else if (opener.bracket_after) return null;
        if (label.len > 999) return null;
        const key = try Characters.normalizeLabel(p.arena, label);
        const definition = p.context.definitions.get(key) orelse return null;
        return .{ .url = definition.url, .title = definition.title, .end = end };
    }

    /// An autolink, raw HTML, or a `<` of text.
    fn angle(p: *Inlines, i: usize) Allocator.Error!usize {
        const s = p.src;
        if (autolinkEnd(s, i)) |auto| {
            const text = s[i + 1 .. auto.end - 1];
            const url = if (auto.email) try std.mem.concat(p.arena, u8, &.{ "mailto:", text }) else text;
            try p.addLink(url, i, auto.end, i + 1, auto.end - 1);
            return auto.end;
        }
        if (htmlEnd(s, i)) |end| {
            _ = try p.append(.{ .kind = .html, .text = s[i..end], .start = i, .end = end });
            return end;
        }
        return p.literal(i, 1);
    }

    /// A link from `start` to `end` whose text is the bytes from `text_start` to `text_end`.
    fn addLink(p: *Inlines, url: []const u8, start: usize, end: usize, text_start: usize, text_end: usize) !void {
        _ = try p.append(.{ .kind = .link_open, .text = url, .start = start, .end = text_start });
        const text = p.src[text_start..text_end];
        _ = try p.appendNode(.{ .kind = .text, .text = text, .start = text_start, .end = text_end });
        _ = try p.appendNode(.{ .kind = .link_close, .start = text_end, .end = end });
    }

    fn reference(p: *Inlines, i: usize) Allocator.Error!usize {
        var buf: [4]u8 = undefined;
        const ref = Characters.reference(p.src[i..], &buf) orelse return p.literal(i, 1);
        return p.decoded(i, ref.len, try p.arena.dupe(u8, ref.text));
    }

    /// A bare address with a scheme, as cmark-gfm links it, or an emoji's shortcode.
    fn colon(p: *Inlines, i: usize) Allocator.Error!usize {
        const s = p.src;
        if (p.brackets.items.len == 0 and i + 3 < s.len and s[i + 1] == '/' and s[i + 2] == '/') url: {
            const pending = p.pending orelse break :url;
            var start = i;
            while (start > pending and std.ascii.isAlphabetic(s[start - 1])) start -= 1;
            const scheme = s[start .. i + 3];
            const schemes = [_][]const u8{ "http://", "https://", "ftp://" };
            for (schemes) |known| {
                if (std.ascii.eqlIgnoreCase(scheme, known)) break;
            } else break :url;
            if (!validHostChar(s[i + 3 ..])) break :url;
            const domain = checkDomain(s[i + 3 ..], true);
            if (domain == 0) break :url;
            var end = i + 3 + domain;
            while (end < s.len and !std.ascii.isWhitespace(s[end]) and s[end] != '<') end += 1;
            end = i + trimAddress(s[i..end]);
            if (end == i) break :url;
            try p.flush(start);
            try p.addLink(s[start..end], start, end, start, end);
            return end;
        }
        if (p.context.options.emoji_shortcodes) emoji: {
            const close = std.mem.findScalarPos(u8, s, i + 1, ':') orelse break :emoji;
            const name = s[i + 1 .. close];
            // At the bounds of words, so "10:30:00" stays text.
            if (i > 0 and std.ascii.isAlphanumeric(s[i - 1])) break :emoji;
            if (close + 1 < s.len and std.ascii.isAlphanumeric(s[close + 1])) break :emoji;
            if (!isShortcodeName(name)) break :emoji;
            _ = try p.append(.{ .kind = .emoji, .text = name, .start = i, .end = close + 1 });
            return close + 1;
        }
        return p.literal(i, 1);
    }

    /// A bare address `www.…`, as cmark-gfm links it.
    fn www(p: *Inlines, i: usize) Allocator.Error!usize {
        const s = p.src;
        if (p.brackets.items.len > 0 or !std.mem.startsWith(u8, s[i..], "www.")) return p.literal(i, 1);
        if (i > 0 and std.mem.findScalar(u8, "*_~(", s[i - 1]) == null and !std.ascii.isWhitespace(s[i - 1])) {
            return p.literal(i, 1);
        }
        var end = i + checkDomain(s[i..], false);
        if (end == i) return p.literal(i, 1);
        while (end < s.len and !std.ascii.isWhitespace(s[end]) and s[end] != '<') end += 1;
        end = i + trimAddress(s[i..end]);
        if (end == i) return p.literal(i, 1);
        try p.addLink(try std.mem.concat(p.arena, u8, &.{ "http://", s[i..end] }), i, end, i, end);
        return end;
    }

    /// CommonMark's "process emphasis", for the delimiters above `bottom`.
    fn processEmphasis(p: *Inlines, bottom: usize) Allocator.Error!void {
        var bottoms: [4][2][3]usize = @splat(@splat(@splat(bottom)));
        var current = bottom;
        while (current < p.delimiters.items.len) {
            const closer_id = p.delimiters.items[current];
            const closer = p.n(closer_id);
            if (!closer.active or !closer.can_close) {
                current += 1;
                continue;
            }
            const which: usize = switch (closer.char) {
                '*' => 0,
                '_' => 1,
                '~' => 2,
                else => 3,
            };
            const floor = &bottoms[which][@intFromBool(closer.can_open)][closer.length % 3];
            var found: ?usize = null;
            var at = current;
            while (at > @max(bottom, floor.*)) {
                at -= 1;
                const opener = p.n(p.delimiters.items[at]);
                if (!opener.active or !opener.can_open or opener.char != closer.char) continue;
                const odd = which < 2 and (closer.can_open or opener.can_close) and
                    closer.length % 3 != 0 and (opener.length + closer.length) % 3 == 0;
                if (odd or (which >= 2 and opener.length != closer.length)) continue;
                found = at;
                break;
            }
            const opener_at = found orelse {
                floor.* = current;
                if (!closer.can_open) closer.active = false;
                current += 1;
                continue;
            };
            const opener_id = p.delimiters.items[opener_at];
            const opener = p.n(opener_id);
            // The inserts at the end move the nodes, and these pointers with them.
            const use: usize = if (which >= 2)
                closer.count
            else if (opener.count >= 2 and closer.count >= 2) 2 else 1;
            const style: Style = switch (closer.char) {
                '~' => .strike,
                '=' => .highlight,
                '_' => if (use == 1) .italic else if (p.context.options.underline_extension) .underline else .bold,
                else => if (use == 1) .italic else .bold,
            };
            for (p.delimiters.items[opener_at + 1 .. current]) |between| p.n(between).active = false;
            opener.count -= use;
            closer.count -= use;
            const open_at = opener.start + opener.count;
            const close_at = closer.start;
            closer.start += use;
            if (opener.count == 0) opener.active = false;
            const closer_done = closer.count == 0;
            if (closer_done) closer.active = false;
            _ = try p.insertAfter(opener_id, .{
                .kind = .open,
                .style = style,
                .start = open_at,
                .end = open_at + use,
            });
            try p.insertBefore(closer_id, .{
                .kind = .close,
                .style = style,
                .start = close_at,
                .end = close_at + use,
            });
            if (closer_done) current += 1;
        }
        for (p.delimiters.items[bottom..]) |id| p.n(id).active = false;
        p.delimiters.shrinkRetainingCapacity(bottom);
    }

    /// GitHub's bare email addresses in the texts that are in no link, as cmark-gfm links them
    /// after the rest is read: `a@b.c`, and `mailto:a@b.c` and `xmpp:a@b.c/d` with their scheme.
    fn emails(p: *Inlines) Allocator.Error!void {
        p.joinTexts();
        var links: usize = 0;
        var at = p.first;
        while (at) |id| : (at = p.n(id).next) {
            const node = p.n(id);
            switch (node.kind) {
                .link_open => links += 1,
                .link_close => links -= 1,
                .text => if (links == 0 and node.end - node.start == node.text.len) try p.email(id, 0),
                else => {},
            }
        }
    }

    /// Makes the delimiters emphasis left texts, and joins each text with the text after it where
    /// both are the bytes read, one after the other.
    fn joinTexts(p: *Inlines) void {
        var at = p.first;
        while (at) |id| : (at = p.n(id).next) {
            const node = p.n(id);
            if (node.kind != .delimiter) continue;
            node.* = .{
                .kind = .text,
                .text = p.src[node.start .. node.start + node.count],
                .start = node.start,
                .end = node.start + node.count,
                .prev = node.prev,
                .next = node.next,
            };
        }
        at = p.first;
        while (at) |id| {
            const node = p.n(id);
            const next_id = node.next orelse break;
            const next = p.n(next_id);
            const joins = node.kind == .text and next.kind == .text and node.end == next.start and
                p.holds(node.text) and p.holds(next.text) and node.text.ptr + node.text.len == next.text.ptr;
            if (!joins) {
                at = next_id;
                continue;
            }
            node.text.len += next.text.len;
            node.end = next.end;
            node.next = next.next;
            if (next.next) |after| p.n(after).prev = id else p.last = id;
        }
    }

    /// Links the first email address in the text `id` from `from` on, and goes on after it.
    fn email(p: *Inlines, id: u32, from: usize) Allocator.Error!void {
        const text = p.n(id).text;
        const at = std.mem.findScalarPos(u8, text, from, '@') orelse return;
        var start = at;
        var mailto = true;
        var xmpp = false;
        while (start > 0) {
            const c = text[start - 1];
            if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, ".+-_", c) != null) {
                start -= 1;
                continue;
            }
            // A scheme before the address, with nothing of a word before it.
            if (c == ':' and mailto and start < at) {
                const colon_at = start - 1;
                const protocol = for ([_][]const u8{ "mailto", "xmpp" }) |name| {
                    if (colon_at < name.len) continue;
                    const name_at = colon_at - name.len;
                    if (!std.mem.eql(u8, text[name_at..colon_at], name)) continue;
                    if (name_at > 0 and std.ascii.isAlphanumeric(text[name_at - 1])) continue;
                    break name;
                } else break;
                start = colon_at - protocol.len;
                mailto = false;
                xmpp = protocol[0] == 'x';
                continue;
            }
            break;
        }
        if (start == at) return p.email(id, at + 1);
        var end = at + 1;
        var periods: usize = 0;
        while (end < text.len) : (end += 1) {
            const c = text[end];
            if (c == '@') return p.email(id, at + 1);
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') continue;
            if (c == '.' and end + 1 < text.len and std.ascii.isAlphanumeric(text[end + 1])) {
                periods += 1;
                continue;
            }
            if (c == '/' and xmpp) continue;
            break;
        }
        const last = text[end - 1];
        const ends_well = std.ascii.isAlphabetic(last) or last == '.';
        if (end - at < 2 or periods == 0 or !ends_well) return p.email(id, at + 1);
        end = at + trimAddress(text[at..end]);
        if (end <= at + 1) return p.email(id, at + 1);
        // The text becomes the text before the address, the link and the text after it.
        const node = p.n(id).*;
        const address = text[start..end];
        const url = if (mailto) try std.mem.concat(p.arena, u8, &.{ "mailto:", address }) else address;
        p.n(id).text = text[0..start];
        p.n(id).end = node.start + start;
        const open = try p.insertAfter(id, .{
            .kind = .link_open,
            .text = url,
            .start = node.start + start,
            .end = node.start + start,
        });
        const inner = try p.insertAfter(open, .{
            .kind = .text,
            .text = address,
            .start = node.start + start,
            .end = node.start + end,
        });
        const close = try p.insertAfter(inner, .{
            .kind = .link_close,
            .start = node.start + end,
            .end = node.start + end,
        });
        if (end < text.len) {
            const rest = try p.insertAfter(close, .{
                .kind = .text,
                .text = text[end..],
                .start = node.start + end,
                .end = node.end,
            });
            try p.email(rest, 0);
        }
    }

    /// The sections of the nodes, nested as their opens and closes say.
    fn build(p: *Inlines, segments: []const Segment) Allocator.Error![]Section {
        const Frame = struct {
            node: ?u32,
            sections: std.ArrayList(Section) = .empty,
            sources: std.ArrayList(Source) = .empty,
        };
        var stack: std.ArrayList(Frame) = .empty;
        try stack.append(p.arena, .{ .node = null });
        var at = p.first;
        while (at) |id| : (at = p.n(id).next) {
            const node = p.n(id).*;
            const top = &stack.items[stack.items.len - 1];
            const end = if (node.kind == .delimiter) node.start + node.count else node.end;
            const source: Source = .{
                .start = sourceAt(segments, node.start),
                .end = endAt(segments, node.start, end),
            };
            const section: Section = section: switch (node.kind) {
                .text, .delimiter => {
                    const text = if (node.kind == .delimiter) p.src[node.start..end] else node.text;
                    if (text.len == 0) continue;
                    const sections = top.sections.items;
                    if (sections.len > 0 and sections[sections.len - 1] == .default) {
                        // A text after a text lengthens it.
                        const before = &sections[sections.len - 1].default;
                        if (p.holds(before.*) and p.holds(text) and before.ptr + before.len == text.ptr) {
                            before.len += text.len;
                        } else {
                            before.* = try std.mem.concat(p.arena, u8, &.{ before.*, text });
                        }
                        top.sources.items[sections.len - 1].end = source.end;
                        continue;
                    }
                    break :section .{ .default = text };
                },
                .code => .{ .code = node.text },
                .html => .{ .html = node.text },
                .emoji => .{ .emoji_shortcode = node.text },
                .hard_break => .hard_break,
                .soft_break => .soft_break,
                .open, .link_open => {
                    try stack.append(p.arena, .{ .node = id });
                    continue;
                },
                .close, .link_close => {
                    const frame = stack.pop().?;
                    const opened = p.n(frame.node.?).*;
                    const children = try sectionsOf(p.arena, frame.sections.items, frame.sources.items);
                    const parent = &stack.items[stack.items.len - 1];
                    const whole: Section = if (node.kind == .close) switch (opened.style) {
                        .italic => .{ .italic = children },
                        .bold => .{ .bold = children },
                        .underline => .{ .underline = children },
                        .strike => .{ .strike_through = children },
                        .highlight => .{ .highlight = children },
                    } else if (opened.image) .{ .image = .{
                        .alt_text = children,
                        .hover_text = opened.title,
                        .path = opened.text,
                        .size = null,
                    } } else .{ .link = .{
                        .title = children,
                        .hover_text = opened.title,
                        .url = opened.text,
                    } };
                    try parent.sections.append(p.arena, whole);
                    try parent.sources.append(p.arena, .{
                        .start = sourceAt(segments, opened.start),
                        .end = source.end,
                    });
                    continue;
                },
            };
            try top.sections.append(p.arena, section);
            try top.sources.append(p.arena, source);
        }
        std.debug.assert(stack.items.len == 1);
        return sectionsOf(p.arena, stack.items[0].sections.items, stack.items[0].sources.items);
    }
};

comptime {
    std.debug.assert(@sizeOf(Section) % @alignOf(Source) == 0);
}

/// `sections` in one allocation with their sources after them, which `Parser.sourcesOf` reads.
fn sectionsOf(arena: Allocator, sections: []const Section, sources: []const Source) Allocator.Error![]Section {
    if (sections.len == 0) return &.{};
    const size = sections.len * (@sizeOf(Section) + @sizeOf(Source));
    const bytes = try arena.alignedAlloc(u8, .of(Section), size);
    const out: [*]Section = @ptrCast(bytes.ptr);
    @memcpy(out[0..sections.len], sections);
    const after: [*]Source = @ptrCast(@alignCast(bytes.ptr + sections.len * @sizeOf(Section)));
    @memcpy(after[0..sources.len], sources);
    return out[0..sections.len];
}

/// Where the byte at `at` of a text is in the buffer read.
fn sourceAt(segments: []const Segment, at: usize) usize {
    var low: usize = 0;
    var high = segments.len;
    while (high - low > 1) {
        const mid = (low + high) / 2;
        if (segments[mid].at <= at) low = mid else high = mid;
    }
    return segments[low].source + (at - segments[low].at);
}

/// Where the bytes of a text from `start` to `end` end in the buffer read.
fn endAt(segments: []const Segment, start: usize, end: usize) usize {
    if (end <= start) return sourceAt(segments, start);
    return sourceAt(segments, end - 1) + 1;
}

fn runLength(s: []const u8, i: usize) usize {
    var end = i;
    while (end < s.len and s[end] == s[i]) end += 1;
    return end - i;
}

/// Past the spaces, tabs and line endings at `from`.
fn skipWhitespace(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) i += 1;
    return i;
}

/// A link label `[…]` at `at`: what is between its brackets, at most 999 bytes with no bracket
/// unescaped, and where it ends.
fn linkLabel(s: []const u8, at: usize) ?struct { text: []const u8, end: usize } {
    if (at >= s.len or s[at] != '[') return null;
    var i = at + 1;
    while (i < s.len and s[i] != ']') : (i += 1) {
        if (s[i] == '[') return null;
        if (s[i] == '\\' and i + 1 < s.len) i += 1;
        if (i - at > 1000) return null;
    }
    if (i >= s.len) return null;
    const text = s[at + 1 .. i];
    if (text.len > 0 and std.mem.trim(u8, text, " \t\n").len == 0) return null;
    return .{ .text = text, .end = i + 1 };
}

/// An autolink `autolinkEnd` read: where it ends, past its `>`, and whether it is an email
/// address, which links to `mailto:` before it.
pub const Autolink = struct { end: usize, email: bool };

/// The autolink that starts at `i` in `s`, as CommonMark reads one: `<scheme:…>`, a URI, or
/// `<address@host>`, an email address. Null where none starts there.
pub fn autolinkEnd(s: []const u8, i: usize) ?Autolink {
    if (i >= s.len or s[i] != '<') return null;
    const close = std.mem.findScalar(u8, s[i..], '>') orelse return null;
    const inner = s[i + 1 .. i + close];
    const end = i + close + 1;
    // A URI: a scheme of 2 to 32 characters, a colon, and no space, control or `<`.
    var scheme: usize = 0;
    while (scheme < inner.len and (std.ascii.isAlphanumeric(inner[scheme]) or
        std.mem.findScalar(u8, "+.-", inner[scheme]) != null)) scheme += 1;
    if (scheme >= 2 and scheme <= 32 and std.ascii.isAlphabetic(inner[0]) and scheme < inner.len and
        inner[scheme] == ':')
    {
        for (inner) |c| if (c <= ' ' or c == '<' or c == 0x7F) return null;
        return .{ .end = end, .email = false };
    }
    // An email address, as HTML's input of email checks it.
    const at = std.mem.findScalar(u8, inner, '@') orelse return null;
    if (at == 0) return null;
    for (inner[0..at]) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) == null) return null;
    }
    var labels = std.mem.splitScalar(u8, inner[at + 1 ..], '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return null;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return null;
    }
    return .{ .end = end, .email = true };
}

/// Where raw HTML that starts at `i` ends: an open or a closing tag, a comment, a processing
/// instruction, a declaration or a CDATA section, as CommonMark 0.31.2 has them.
fn htmlEnd(s: []const u8, i: usize) ?usize {
    const rest = s[i..];
    if (rest.len < 3) return null;
    if (std.mem.startsWith(u8, rest, "<!--")) {
        if (std.mem.startsWith(u8, rest, "<!-->")) return i + 5;
        if (std.mem.startsWith(u8, rest, "<!--->")) return i + 6;
        const close = std.mem.find(u8, rest[4..], "-->") orelse return null;
        return i + 4 + close + 3;
    }
    if (std.mem.startsWith(u8, rest, "<?")) {
        const close = std.mem.find(u8, rest[2..], "?>") orelse return null;
        return i + 2 + close + 2;
    }
    if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
        const close = std.mem.find(u8, rest[9..], "]]>") orelse return null;
        return i + 9 + close + 3;
    }
    if (rest[1] == '!') {
        if (!std.ascii.isAlphabetic(rest[2])) return null;
        const close = std.mem.findScalar(u8, rest, '>') orelse return null;
        return i + close + 1;
    }
    return if (Blocks.completeTag(rest)) |len| i + len else null;
}

/// An emoji shortcode's name, like `smile` or `+1`: no spaces or punctuation, so prose between
/// two colons stays text.
fn isShortcodeName(text: []const u8) bool {
    var has_alphanumeric = false;
    for (text) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => has_alphanumeric = true,
        '_', '+', '-' => {},
        else => return false,
    };
    // So ":-:" and ":---:" stay text.
    return has_alphanumeric;
}

/// Whether the character at the start of `s` may be in a host: it is neither whitespace nor
/// punctuation.
fn validHostChar(s: []const u8) bool {
    if (s.len == 0) return false;
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return false;
    if (len > s.len) return false;
    const cp = std.unicode.utf8Decode(s[0..len]) catch return false;
    return !Characters.isWhitespace(cp) and !Characters.isPunctuation(cp);
}

/// How long the domain at the start of `s` is, as cmark-gfm checks it: host characters, hyphens
/// and underscores in segments parted by periods, with no underscore in the last two, and a
/// period at least where `short` is not allowed; 0 where it is none.
fn checkDomain(s: []const u8, short: bool) usize {
    if (s.len < 2) return 0;
    var periods: usize = 0;
    var underscores_before: usize = 0;
    var underscores: usize = 0;
    var i: usize = 1;
    while (i < s.len - 1) : (i += 1) {
        if (s[i] == '\\' and i < s.len - 2) i += 1;
        if (s[i] == '_') {
            underscores += 1;
        } else if (s[i] == '.') {
            underscores_before = underscores;
            underscores = 0;
            periods += 1;
        } else if (!validHostChar(s[i..]) and s[i] != '-') break;
    }
    if ((underscores_before > 0 or underscores > 0) and periods <= 10) return 0;
    if (short) return i;
    return if (periods > 0) i else 0;
}

/// The length of the bare address `s` without what cmark-gfm leaves out of it: what follows a
/// `<`, the punctuation that ends it, a `)` it doesn't open, and a reference to a character.
fn trimAddress(s: []const u8) usize {
    var end = std.mem.findScalar(u8, s, '<') orelse s.len;
    while (end > 0) {
        const last = s[end - 1];
        if (std.mem.findScalar(u8, "?!.,:*_~'\"", last) != null) {
            end -= 1;
        } else if (last == ';') {
            var name = end - 1;
            while (name > 0 and std.ascii.isAlphabetic(s[name - 1])) name -= 1;
            end = if (name > 0 and name < end - 1 and s[name - 1] == '&') name - 1 else end - 1;
        } else if (last == ')') {
            const opening = std.mem.count(u8, s[0..end], "(");
            const closing = std.mem.count(u8, s[0..end], ")");
            if (closing <= opening) break;
            end -= 1;
        } else break;
    }
    return end;
}
