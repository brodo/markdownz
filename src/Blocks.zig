//! The blocks of a Markdown text as a tree, read line by line as CommonMark 0.31.2 reads them
//! (its appendix, "A parsing strategy", which cmark follows), with the tables of GitHub's
//! extension as cmark-gfm reads them: the containers open at a line are matched first, then the
//! blocks a line starts, then its text is added to the block that takes it. Every block keeps the
//! lines it was read from and where in the text it starts; `Parser.zig` makes nodes of them.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    document,
    quote,
    list,
    item,
    paragraph,
    heading,
    rule,
    fenced_code,
    indented_code,
    html,
    table,
};

/// A line a leaf block holds, from where its containers' markers end.
pub const Line = struct {
    text: []const u8,
    /// Its place among the text's lines.
    index: u32,
    /// Where `text` starts in the text read; where a tab was taken in part, where that tab is.
    start: usize,
    /// Whether it continues a paragraph without the markers of the containers the paragraph is in.
    lazy: bool = false,
};

pub const Node = struct {
    kind: Kind,
    parent: ?u32,
    children: std.ArrayList(u32) = .empty,
    open: bool = true,
    /// Where the block starts in the text: where the markers of its containers end on its first
    /// line.
    start: usize,
    /// The first and the last line of the text the block was read from; a container's last is
    /// its own, and its children's are read with `Tree.lastLine`.
    first_line: u32,
    last_line: u32,
    /// What a paragraph, a code block, an HTML block or a table holds; a heading's text, one
    /// line. A table's are its header, its delimiter row and its rows.
    lines: std.ArrayList(Line) = .empty,
    /// A heading's level, and whether it is a paragraph underlined, whose lines are its text,
    /// or a line of `#`, whose closing `#`s its text still has.
    level: u8 = 0,
    setext: bool = false,
    /// A list's or an item's marker.
    list: ListData = .{},
    /// A fenced code block's fence, and its info string as written.
    fence: Fence = .{},
    info: []const u8 = "",
    /// An HTML block's kind, 1 to 7, which says where it ends.
    html_kind: u3 = 0,
    /// Whether a fenced code block met its closing fence, or an HTML block what its kind ends at.
    ended: bool = false,
    /// Whether a paragraph was tried as a table's header and is none; it is not tried again.
    table_tried: bool = false,
};

pub const ListData = struct {
    ordered: bool = false,
    /// `-`, `+` or `*` for a bullet; `.` or `)` after a number.
    char: u8 = 0,
    start: u32 = 0,
    marker_offset: usize = 0,
    padding: usize = 0,
};

pub const Fence = struct {
    char: u8 = 0,
    len: usize = 0,
    offset: usize = 0,
};

pub const Tree = struct {
    nodes: []const Node,
    /// The bytes of each line of the text, its line ending left out.
    line_starts: []const usize,
    line_ends: []const usize,

    pub fn node(tree: Tree, id: u32) *const Node {
        return &tree.nodes[id];
    }

    /// The last line of a block or of what it holds.
    pub fn lastLine(tree: Tree, id: u32) u32 {
        const n = tree.node(id);
        var last = n.last_line;
        for (n.children.items) |child| last = @max(last, tree.lastLine(child));
        return last;
    }
};

const tab_stop = 4;

/// Reads `text` from `from` into a tree, allocated in `arena`; node 0 is the document. Containers
/// nest `max_depth` deep at most: a marker deeper is text.
pub fn parse(arena: Allocator, text: []const u8, from: usize, max_depth: usize) Allocator.Error!Tree {
    var p: Parser = .{ .arena = arena, .max_depth = max_depth };
    try p.nodes.append(arena, .{ .kind = .document, .parent = null, .start = from, .first_line = 0, .last_line = 0 });
    var starts: std.ArrayList(usize) = .empty;
    var ends: std.ArrayList(usize) = .empty;
    var at = from;
    while (at < text.len) {
        var end = at;
        while (end < text.len and text[end] != '\n' and text[end] != '\r') end += 1;
        try starts.append(arena, at);
        try ends.append(arena, end);
        p.line_start = at;
        try p.line(text[at..end], @intCast(starts.items.len - 1));
        at = end;
        if (std.mem.startsWith(u8, text[at..], "\r\n")) {
            at += 2;
        } else if (at < text.len) at += 1;
    }
    while (p.tip != 0) p.close(p.tip);
    p.close(0);
    return .{ .nodes = p.nodes.items, .line_starts = starts.items, .line_ends = ends.items };
}

const Parser = struct {
    arena: Allocator,
    max_depth: usize,
    nodes: std.ArrayList(Node) = .empty,
    /// The deepest block open.
    tip: u32 = 0,

    // The line read and where in it the reading is: its byte, its column, and whether the tab
    // at that byte is consumed in part.
    text: []const u8 = "",
    line_start: usize = 0,
    index: u32 = 0,
    offset: usize = 0,
    column: usize = 0,
    partial_tab: bool = false,
    first_nonspace: usize = 0,
    first_nonspace_column: usize = 0,
    indent: usize = 0,
    blank: bool = false,

    fn n(p: *Parser, id: u32) *Node {
        return &p.nodes.items[id];
    }

    fn peek(p: *Parser, at: usize) u8 {
        return if (at < p.text.len) p.text[at] else '\n';
    }

    fn findNonspace(p: *Parser) void {
        var to_tab = tab_stop - (p.column % tab_stop);
        p.first_nonspace = p.offset;
        p.first_nonspace_column = p.column;
        while (p.first_nonspace < p.text.len) : (p.first_nonspace += 1) {
            switch (p.text[p.first_nonspace]) {
                ' ' => {
                    p.first_nonspace_column += 1;
                    to_tab -= 1;
                    if (to_tab == 0) to_tab = tab_stop;
                },
                '\t' => {
                    p.first_nonspace_column += to_tab;
                    to_tab = tab_stop;
                },
                else => break,
            }
        }
        p.indent = p.first_nonspace_column - p.column;
        p.blank = p.first_nonspace >= p.text.len;
    }

    /// Moves on `count` bytes, or `count` columns where `columns`, of which a tab may be a part.
    fn advance(p: *Parser, count_in: usize, columns: bool) void {
        var count = count_in;
        while (count > 0 and p.offset < p.text.len) {
            if (p.text[p.offset] == '\t') {
                const to_tab = tab_stop - (p.column % tab_stop);
                if (columns) {
                    p.partial_tab = to_tab > count;
                    const by = @min(count, to_tab);
                    p.column += by;
                    if (!p.partial_tab) p.offset += 1;
                    count -= by;
                } else {
                    p.partial_tab = false;
                    p.column += to_tab;
                    p.offset += 1;
                    count -= 1;
                }
            } else {
                p.partial_tab = false;
                p.offset += 1;
                p.column += 1;
                count -= 1;
            }
        }
    }

    fn advanceToNonspace(p: *Parser) void {
        p.advance(p.first_nonspace - p.offset, false);
    }

    fn advanceToEnd(p: *Parser) void {
        p.advance(p.text.len - p.offset, false);
    }

    /// Where the reading is, in the text.
    fn here(p: *Parser) usize {
        return p.line_start + p.offset;
    }

    /// The rest of the line, a tab consumed in part given as the spaces left of it.
    fn rest(p: *Parser) Allocator.Error![]const u8 {
        if (!p.partial_tab) return p.text[p.offset..];
        const spaces = tab_stop - (p.column % tab_stop);
        const out = try p.arena.alloc(u8, spaces + p.text.len - p.offset - 1);
        @memset(out[0..spaces], ' ');
        @memcpy(out[spaces..], p.text[p.offset + 1 ..]);
        return out;
    }

    fn addLine(p: *Parser, id: u32) Allocator.Error!void {
        try p.n(id).lines.append(p.arena, .{ .text = try p.rest(), .index = p.index, .start = p.here() });
        p.n(id).last_line = p.index;
    }

    fn lastOpenChild(p: *Parser, id: u32) ?u32 {
        const children = p.n(id).children.items;
        if (children.len == 0) return null;
        const last = children[children.len - 1];
        return if (p.n(last).open) last else null;
    }

    fn close(p: *Parser, id: u32) void {
        const node = p.n(id);
        node.open = false;
        if (node.kind == .indented_code) {
            while (node.lines.items.len > 0 and isBlank(node.lines.items[node.lines.items.len - 1].text)) {
                _ = node.lines.pop();
            }
            if (node.lines.items.len > 0) node.last_line = node.lines.items[node.lines.items.len - 1].index;
        }
        if (node.parent) |parent| {
            if (p.tip == id) p.tip = parent;
        }
    }

    /// Closes the blocks open below `keep`.
    fn closeBelow(p: *Parser, keep: u32) void {
        while (p.tip != keep) p.close(p.tip);
    }

    fn addChild(p: *Parser, parent_in: u32, kind: Kind, from: usize) Allocator.Error!u32 {
        var parent = parent_in;
        while (!canContain(p.n(parent).kind, kind)) {
            const up = p.n(parent).parent.?;
            p.close(parent);
            parent = up;
        }
        const id: u32 = @intCast(p.nodes.items.len);
        try p.nodes.append(p.arena, .{
            .kind = kind,
            .parent = parent,
            .start = from,
            .first_line = p.index,
            .last_line = p.index,
        });
        try p.n(parent).children.append(p.arena, id);
        p.tip = id;
        return id;
    }

    /// How many containers hold `id`, the document left out.
    fn depth(p: *Parser, id: u32) usize {
        var count: usize = 0;
        var up = p.n(id).parent;
        while (up) |at| : (up = p.n(at).parent) count += 1;
        return count;
    }

    fn line(p: *Parser, text: []const u8, index: u32) Allocator.Error!void {
        p.text = text;
        p.index = index;
        p.offset = 0;
        p.column = 0;
        p.partial_tab = false;

        // The containers open, matched by the line's markers.
        var container: u32 = 0;
        var all_matched = true;
        while (p.lastOpenChild(container)) |child| {
            p.findNonspace();
            const matched = switch (p.n(child).kind) {
                .quote => p.quotePrefix(),
                .item => p.itemPrefix(child),
                .fenced_code => switch (p.fencePrefix(child)) {
                    .matched => true,
                    .unmatched => false,
                    .closed => return,
                },
                .indented_code => p.indentedPrefix(),
                .html => html: {
                    if (p.n(child).html_kind <= 5 or !p.blank) break :html true;
                    p.n(child).ended = true;
                    break :html false;
                },
                .paragraph => !p.blank,
                .table => !p.blank and !isEmptyRow(p.text[p.first_nonspace..]),
                .document, .list, .heading, .rule => true,
            };
            if (!matched) {
                all_matched = false;
                break;
            }
            container = child;
        }
        const last_matched = container;
        // The lines of a quote and of a list's item are those whose markers or indent they match,
        // a line of `>` alone among them.
        if (!isBlank(text)) {
            var up: ?u32 = last_matched;
            while (up) |id| : (up = p.n(id).parent) {
                if (p.n(id).kind == .quote or p.n(id).kind == .item) p.n(id).last_line = index;
            }
        }

        // The blocks the line starts.
        var maybe_lazy = p.n(p.tip).kind == .paragraph;
        var started = false;
        var depth_now = p.depth(container);
        while (true) {
            const kind = p.n(container).kind;
            if (kind == .fenced_code or kind == .indented_code or kind == .html) break;
            const at = p.here();
            p.findNonspace();
            const indented = p.indent >= 4;
            const c = p.peek(p.first_nonspace);
            const deep = depth_now >= p.max_depth;
            if (!indented and c == '>' and !deep) {
                p.advance(p.first_nonspace + 1 - p.offset, false);
                if (p.peek(p.offset) == ' ' or p.peek(p.offset) == '\t') p.advance(1, true);
                try p.start(&started, last_matched);
                container = try p.addChild(container, .quote, at);
            } else if (!indented and atxLevel(p.text[p.first_nonspace..]) != null) {
                const level = atxLevel(p.text[p.first_nonspace..]).?;
                p.advance(p.first_nonspace + level - p.offset, false);
                try p.start(&started, last_matched);
                container = try p.addChild(container, .heading, at);
                p.n(container).level = level;
                p.findNonspace();
                p.advanceToNonspace();
                try p.addLine(container);
                p.close(container);
                return;
            } else if (!indented and fenceOpen(p.text[p.first_nonspace..]) != null) {
                const len = fenceOpen(p.text[p.first_nonspace..]).?;
                const fence: Fence = .{ .char = c, .len = len, .offset = p.indent };
                try p.start(&started, last_matched);
                container = try p.addChild(container, .fenced_code, at);
                p.n(container).fence = fence;
                p.n(container).info = std.mem.trim(u8, p.text[p.first_nonspace + len ..], " \t");
                p.advanceToEnd();
                return;
            } else if (!indented and htmlStart(p.text[p.first_nonspace..], kind == .paragraph) != null) {
                const html_kind = htmlStart(p.text[p.first_nonspace..], kind == .paragraph).?;
                try p.start(&started, last_matched);
                container = try p.addChild(container, .html, at);
                p.n(container).html_kind = html_kind;
                break;
            } else if (!indented and kind == .paragraph and setextLevel(p.text[p.first_nonspace..]) != null and
                !try allDefinitions(p.arena, p.n(container).lines.items))
            {
                p.n(container).kind = .heading;
                p.n(container).level = setextLevel(p.text[p.first_nonspace..]).?;
                p.n(container).setext = true;
                p.n(container).last_line = p.index;
                p.close(container);
                return;
            } else if (!indented and !(kind == .paragraph and !all_matched) and isRule(p.text[p.first_nonspace..])) {
                try p.start(&started, last_matched);
                container = try p.addChild(container, .rule, at);
                p.close(container);
                return;
            } else if ((!indented or kind == .list) and p.indent < 4 and !deep and
                p.listMarker(kind == .paragraph) != null)
            {
                var data, const width = p.listMarker(kind == .paragraph).?;
                p.advance(p.first_nonspace + width - p.offset, false);
                const saved = .{ p.offset, p.column, p.partial_tab };
                while (p.column - saved[1] <= 5 and (p.peek(p.offset) == ' ' or p.peek(p.offset) == '\t')) {
                    p.advance(1, true);
                }
                const spaces = p.column - saved[1];
                if (spaces >= 5 or spaces < 1 or p.offset >= p.text.len) {
                    data.padding = width + 1;
                    p.offset, p.column, p.partial_tab = saved;
                    if (spaces > 0) p.advance(1, true);
                } else data.padding = width + spaces;
                data.marker_offset = p.indent;
                try p.start(&started, last_matched);
                if (kind != .list or !listsMatch(p.n(container).list, data)) {
                    container = try p.addChild(container, .list, at);
                    p.n(container).list = data;
                    depth_now += 1;
                }
                container = try p.addChild(container, .item, at);
                p.n(container).list = data;
            } else if (indented and !maybe_lazy and !p.blank) {
                p.advance(tab_stop, true);
                try p.start(&started, last_matched);
                container = try p.addChild(container, .indented_code, at);
                break;
            } else break;
            depth_now += 1;
            if (p.n(container).kind == .paragraph) break;
            maybe_lazy = false;
        }

        // The line's text, to the block that takes it.
        p.findNonspace();
        if (!started and p.tip != last_matched and container == last_matched and !p.blank and
            p.n(p.tip).kind == .paragraph)
        {
            try p.addLine(p.tip);
            const lines = p.n(p.tip).lines.items;
            lines[lines.len - 1].lazy = true;
            return;
        }
        p.closeBelow(container);
        switch (p.n(container).kind) {
            .fenced_code, .indented_code, .table => try p.addLine(container),
            .html => {
                try p.addLine(container);
                if (htmlEnds(p.n(container).html_kind, p.text)) {
                    p.n(container).ended = true;
                    p.close(container);
                }
            },
            .paragraph => if (!p.blank) {
                if (p.indent < 4 and try p.tableStart(container)) return;
                try p.addLine(container);
            },
            else => if (!p.blank) {
                const at = p.here();
                p.advanceToNonspace();
                const para = try p.addChild(container, .paragraph, at);
                try p.addLine(para);
            },
        }
    }

    /// Before the first block a line starts, the blocks it didn't match are closed.
    fn start(p: *Parser, started: *bool, last_matched: u32) Allocator.Error!void {
        if (started.*) return;
        started.* = true;
        p.closeBelow(last_matched);
    }

    /// Whether the line is a delimiter row under the paragraph `id`, whose last line is a row of
    /// as many cells: the paragraph's last line is then a table's header, and the lines before it
    /// a paragraph still.
    fn tableStart(p: *Parser, id: u32) Allocator.Error!bool {
        const para = p.n(id);
        if (para.table_tried) return false;
        const delimiter = p.text[p.first_nonspace..];
        const columns = delimiterColumns(delimiter) orelse return false;
        const header = para.lines.items[para.lines.items.len - 1];
        if (cellCount(header.text) != columns) {
            para.table_tried = true;
            return false;
        }
        var table = id;
        if (para.lines.items.len == 1) {
            para.kind = .table;
        } else {
            _ = para.lines.pop();
            para.last_line = para.lines.items[para.lines.items.len - 1].index;
            const parent = para.parent.?;
            p.close(id);
            table = try p.addChild(parent, .table, header.start);
            p.n(table).first_line = header.index;
            try p.n(table).lines.append(p.arena, header);
        }
        p.advanceToNonspace();
        try p.addLine(table);
        return true;
    }

    fn quotePrefix(p: *Parser) bool {
        if (p.indent > 3 or p.peek(p.first_nonspace) != '>') return false;
        p.advance(p.indent + 1, true);
        if (p.peek(p.offset) == ' ' or p.peek(p.offset) == '\t') p.advance(1, true);
        return true;
    }

    fn itemPrefix(p: *Parser, id: u32) bool {
        const data = p.n(id).list;
        if (p.indent >= data.marker_offset + data.padding) {
            p.advance(data.marker_offset + data.padding, true);
            return true;
        }
        if (p.blank and p.n(id).children.items.len > 0) {
            p.advanceToNonspace();
            return true;
        }
        return false;
    }

    fn fencePrefix(p: *Parser, id: u32) enum { matched, unmatched, closed } {
        const fence = p.n(id).fence;
        if (p.indent <= 3 and p.peek(p.first_nonspace) == fence.char) {
            const line_rest = p.text[p.first_nonspace..];
            var len: usize = 0;
            while (len < line_rest.len and line_rest[len] == fence.char) len += 1;
            if (len >= fence.len and isBlank(line_rest[len..])) {
                p.n(id).last_line = p.index;
                p.n(id).ended = true;
                p.close(id);
                return .closed;
            }
        }
        var left = fence.offset;
        while (left > 0 and (p.peek(p.offset) == ' ' or p.peek(p.offset) == '\t')) : (left -= 1) {
            p.advance(1, true);
        }
        return .matched;
    }

    fn indentedPrefix(p: *Parser) bool {
        if (p.indent >= 4) {
            p.advance(tab_stop, true);
            return true;
        }
        if (p.blank) {
            p.advanceToNonspace();
            return true;
        }
        return false;
    }

    /// A list item's marker where the line has one: its data and its width.
    fn listMarker(p: *Parser, interrupts_paragraph: bool) ?struct { ListData, usize } {
        const at = p.first_nonspace;
        var pos = at;
        var data: ListData = .{};
        const c = p.peek(pos);
        if (c == '-' or c == '+' or c == '*') {
            pos += 1;
            data.char = c;
        } else if (std.ascii.isDigit(c)) {
            var digits: usize = 0;
            while (digits < 9 and std.ascii.isDigit(p.peek(pos))) : (digits += 1) {
                data.start = data.start * 10 + (p.peek(pos) - '0');
                pos += 1;
            }
            const delimiter = p.peek(pos);
            if (delimiter != '.' and delimiter != ')') return null;
            if (interrupts_paragraph and data.start != 1) return null;
            pos += 1;
            data.ordered = true;
            data.char = delimiter;
        } else return null;
        const after = p.peek(pos);
        if (after != ' ' and after != '\t' and after != '\n') return null;
        if (interrupts_paragraph and isBlank(p.text[@min(pos, p.text.len)..])) return null;
        return .{ data, pos - at };
    }
};

fn canContain(parent: Kind, child: Kind) bool {
    return switch (parent) {
        .document, .quote, .item => child != .item,
        .list => child == .item,
        else => false,
    };
}

fn listsMatch(a: ListData, b: ListData) bool {
    return a.ordered == b.ordered and a.char == b.char;
}

fn isBlank(text: []const u8) bool {
    for (text) |c| if (c != ' ' and c != '\t') return false;
    return true;
}

/// An ATX heading's level, where `text`, from its first character not a space, starts one.
fn atxLevel(text: []const u8) ?u8 {
    var level: usize = 0;
    while (level < text.len and level <= 6 and text[level] == '#') level += 1;
    if (level == 0 or level > 6) return null;
    if (level < text.len and text[level] != ' ' and text[level] != '\t') return null;
    return @intCast(level);
}

/// The length of a code fence's opening, where `text` starts one.
fn fenceOpen(text: []const u8) ?usize {
    if (text.len == 0 or (text[0] != '`' and text[0] != '~')) return null;
    var len: usize = 0;
    while (len < text.len and text[len] == text[0]) len += 1;
    if (len < 3) return null;
    if (text[0] == '`' and std.mem.findScalar(u8, text[len..], '`') != null) return null;
    return len;
}

fn setextLevel(text: []const u8) ?u8 {
    if (text.len == 0 or (text[0] != '=' and text[0] != '-')) return null;
    var len: usize = 0;
    while (len < text.len and text[len] == text[0]) len += 1;
    if (!isBlank(text[len..])) return null;
    return if (text[0] == '=') 1 else 2;
}

fn isRule(text: []const u8) bool {
    if (text.len == 0 or (text[0] != '-' and text[0] != '_' and text[0] != '*')) return false;
    var count: usize = 0;
    for (text) |c| {
        if (c == text[0]) {
            count += 1;
        } else if (c != ' ' and c != '\t') return false;
    }
    return count >= 3;
}

const raw_tags = [_][]const u8{ "pre", "script", "style", "textarea" };

const block_tags = [_][]const u8{
    "address",  "article",  "aside",    "base",       "basefont", "blockquote", "body",   "caption",
    "center",   "col",      "colgroup", "dd",         "details",  "dialog",     "dir",    "div",
    "dl",       "dt",       "fieldset", "figcaption", "figure",   "footer",     "form",   "frame",
    "frameset", "h1",       "h2",       "h3",         "h4",       "h5",         "h6",     "head",
    "header",   "hr",       "html",     "iframe",     "legend",   "li",         "link",   "main",
    "menu",     "menuitem", "nav",      "noframes",   "ol",       "optgroup",   "option", "p",
    "param",    "search",   "section",  "summary",    "table",    "tbody",      "td",     "tfoot",
    "th",       "thead",    "title",    "tr",         "track",    "ul",
};

/// The kind of HTML block `text`, from its first character not a space, starts; the seventh
/// can't interrupt a paragraph.
fn htmlStart(text: []const u8, in_paragraph: bool) ?u3 {
    if (text.len < 2 or text[0] != '<') return null;
    const after = text[1..];
    for (raw_tags) |tag| {
        if (std.ascii.startsWithIgnoreCase(after, tag) and endsTagName(after[tag.len..])) return 1;
    }
    if (std.mem.startsWith(u8, after, "!--")) return 2;
    if (after[0] == '?') return 3;
    if (after[0] == '!' and after.len > 1 and std.ascii.isAlphabetic(after[1])) return 4;
    if (std.mem.startsWith(u8, after, "![CDATA[")) return 5;
    const name = if (after[0] == '/') after[1..] else after;
    for (block_tags) |tag| {
        if (!std.ascii.startsWithIgnoreCase(name, tag)) continue;
        const tail = name[tag.len..];
        if (endsTagName(tail) or std.mem.startsWith(u8, tail, "/>")) return 6;
    }
    if (!in_paragraph) {
        if (completeTag(text)) |end| if (isBlank(text[end..])) return 7;
    }
    return null;
}

fn endsTagName(tail: []const u8) bool {
    return tail.len == 0 or tail[0] == ' ' or tail[0] == '\t' or tail[0] == '>';
}

/// Whether `text` ends an HTML block of `kind`; the sixth and seventh end before a blank line.
fn htmlEnds(kind: u3, text: []const u8) bool {
    return switch (kind) {
        1 => closesRawTag(text),
        2 => std.mem.find(u8, text, "-->") != null,
        3 => std.mem.find(u8, text, "?>") != null,
        4 => std.mem.findScalar(u8, text, '>') != null,
        5 => std.mem.find(u8, text, "]]>") != null,
        else => false,
    };
}

/// Whether `text` holds `</pre>`, `</script>`, `</style>` or `</textarea>`, in any case.
fn closesRawTag(text: []const u8) bool {
    var at: usize = 0;
    while (std.mem.find(u8, text[at..], "</")) |found| {
        const tail = text[at + found + 2 ..];
        for (raw_tags) |tag| {
            if (std.ascii.startsWithIgnoreCase(tail, tag) and tail.len > tag.len and tail[tag.len] == '>') return true;
        }
        at += found + 2;
    }
    return false;
}

/// Where a complete open or closing tag that starts `text` ends, as CommonMark's raw HTML has it.
pub fn completeTag(text: []const u8) ?usize {
    if (text.len < 3 or text[0] != '<') return null;
    var at: usize = 1;
    const closing = text[at] == '/';
    if (closing) at += 1;
    if (at >= text.len or !std.ascii.isAlphabetic(text[at])) return null;
    while (at < text.len and (std.ascii.isAlphanumeric(text[at]) or text[at] == '-')) at += 1;
    if (closing) {
        while (at < text.len and isHtmlSpace(text[at])) at += 1;
        return if (at < text.len and text[at] == '>') at + 1 else null;
    }
    while (true) {
        const before = at;
        while (at < text.len and isHtmlSpace(text[at])) at += 1;
        if (at >= text.len) return null;
        if (text[at] == '>') return at + 1;
        if (text[at] == '/') return if (at + 1 < text.len and text[at + 1] == '>') at + 2 else null;
        if (at == before) return null;
        // An attribute: its name, and maybe a value.
        if (!(std.ascii.isAlphabetic(text[at]) or text[at] == '_' or text[at] == ':')) return null;
        while (at < text.len and (std.ascii.isAlphanumeric(text[at]) or
            std.mem.findScalar(u8, "_.:-", text[at]) != null)) at += 1;
        var look = at;
        while (look < text.len and isHtmlSpace(text[look])) look += 1;
        if (look >= text.len or text[look] != '=') continue;
        at = look + 1;
        while (at < text.len and isHtmlSpace(text[at])) at += 1;
        if (at >= text.len) return null;
        if (text[at] == '"' or text[at] == '\'') {
            const end = std.mem.findScalar(u8, text[at + 1 ..], text[at]) orelse return null;
            at += end + 2;
        } else {
            const value_start = at;
            while (at < text.len and std.mem.findScalar(u8, " \t\n\"'=<>`", text[at]) == null) at += 1;
            if (at == value_start) return null;
        }
    }
}

fn isHtmlSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

// Tables, as cmark-gfm reads them: a row's cells are parted by pipes not escaped, the first and
// the last optional, and a delimiter row's cells are hyphens with a colon before them, after
// them or both.

/// The cells of a row, each without the spaces around it, `\|` still as written.
pub fn cells(arena: Allocator, row: []const u8) Allocator.Error![]const []const u8 {
    var s = std.mem.trim(u8, row, " \t");
    if (s.len > 0 and s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|' and !escaped(s, s.len - 1)) s = s[0 .. s.len - 1];
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c != '|' or escaped(s, i)) continue;
        try out.append(arena, std.mem.trim(u8, s[start..i], " \t"));
        start = i + 1;
    }
    try out.append(arena, std.mem.trim(u8, s[start..], " \t"));
    return out.items;
}

/// How many cells a row has.
fn cellCount(row: []const u8) usize {
    var s = std.mem.trim(u8, row, " \t");
    if (s.len > 0 and s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|' and !escaped(s, s.len - 1)) s = s[0 .. s.len - 1];
    var count: usize = 1;
    for (s, 0..) |c, i| {
        if (c == '|' and !escaped(s, i)) count += 1;
    }
    return count;
}

/// Whether a row has no cell: it is a pipe alone.
fn isEmptyRow(row: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, row, " \t"), "|");
}

/// Whether the pipe at `at` is escaped: as in GitHub's tables, a backslash before a pipe escapes
/// it, whatever comes before the backslash.
fn escaped(s: []const u8, at: usize) bool {
    return at > 0 and s[at - 1] == '\\';
}

/// The alignment a delimiter cell names, null where it is none.
pub fn alignment(cell: []const u8) ?Alignment {
    const left = cell.len > 0 and cell[0] == ':';
    const right = cell.len > 1 and cell[cell.len - 1] == ':';
    const hyphens = cell[@intFromBool(left) .. cell.len - @intFromBool(right)];
    if (hyphens.len == 0 or std.mem.findNone(u8, hyphens, "-") != null) return null;
    return if (left and right) .center else if (left) .left else if (right) .right else .none;
}

pub const Alignment = enum { none, left, right, center };

/// How many columns a delimiter row has, null where the line is none.
fn delimiterColumns(row: []const u8) ?usize {
    var s = std.mem.trim(u8, row, " \t");
    if (s.len == 0) return null;
    if (s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|') s = s[0 .. s.len - 1];
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, s, '|');
    while (it.next()) |cell| : (count += 1) {
        _ = alignment(std.mem.trim(u8, cell, " \t")) orelse return null;
    }
    return count;
}

// Link reference definitions, which start a paragraph and are taken out of it when it closes.

/// A link reference definition, its slices as written, escapes and all; `title` is empty where it
/// has none.
pub const Definition = struct {
    label: []const u8,
    url: []const u8,
    title: []const u8,
    /// Where it ends in the text read: at the end of a line.
    end: usize,
};

/// A paragraph's lines without the spaces that start them, joined by line feeds.
pub fn content(arena: Allocator, lines: []const Line) Allocator.Error![]const u8 {
    if (lines.len == 1) return std.mem.trimStart(u8, lines[0].text, " \t");
    var out: std.ArrayList(u8) = .empty;
    for (lines, 0..) |l, i| {
        if (i > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, std.mem.trimStart(u8, l.text, " \t"));
    }
    return out.items;
}

/// Whether a paragraph's lines are link reference definitions, each of them.
fn allDefinitions(arena: Allocator, lines: []const Line) Allocator.Error!bool {
    if (lines.len == 0 or !std.mem.startsWith(u8, std.mem.trimStart(u8, lines[0].text, " \t"), "[")) return false;
    const text = try content(arena, lines);
    var at: usize = 0;
    while (at < text.len) {
        const definition = parseDefinition(text[at..]) orelse return false;
        at += definition.end + 1;
    }
    return true;
}

/// The link reference definition `text`, a paragraph's content from the start of one of its
/// lines, starts with, as CommonMark 0.31.2 has it: a label of up to 999 characters with no
/// bracket unescaped and not all blank, a colon, a destination in angle brackets or without
/// spaces and with balanced parentheses, and maybe a title in double or single quotes or
/// parentheses after a space, each of them maybe on a line of its own. A label that starts with
/// `^` is a footnote's, and no link's.
pub fn parseDefinition(text: []const u8) ?Definition {
    if (text.len < 4 or text[0] != '[' or text[1] == '^') return null;
    var at: usize = 1;
    while (at < text.len and text[at] != ']') : (at += 1) {
        if (text[at] == '[') return null;
        if (text[at] == '\\') at += 1;
    }
    if (at >= text.len or at > 1000) return null;
    const label = text[1..at];
    if (std.mem.trim(u8, label, " \t\n").len == 0) return null;
    at += 1;
    if (at >= text.len or text[at] != ':') return null;
    at = skipSpace(text, at + 1, true);
    if (at >= text.len) return null;

    var url: []const u8 = undefined;
    if (text[at] == '<') {
        const start = at + 1;
        at = start;
        while (at < text.len and text[at] != '>') : (at += 1) {
            if (text[at] == '<' or text[at] == '\n') return null;
            if (text[at] == '\\') at += 1;
        }
        if (at >= text.len) return null;
        url = text[start..at];
        at += 1;
    } else {
        const start = at;
        var parens: usize = 0;
        while (at < text.len and text[at] > ' ' and text[at] != 0x7f) : (at += 1) {
            switch (text[at]) {
                '\\' => if (at + 1 < text.len and text[at + 1] > ' ') {
                    at += 1;
                },
                '(' => parens += 1,
                ')' => {
                    if (parens == 0) break;
                    parens -= 1;
                },
                else => {},
            }
        }
        if (parens != 0) return null;
        url = text[start..at];
        if (url.len == 0) return null;
    }

    // Without a title, the definition ends where the destination's line does.
    const after_url = skipSpace(text, at, false);
    const without: ?Definition = if (after_url >= text.len or text[after_url] == '\n')
        .{ .label = label, .url = url, .title = "", .end = after_url }
    else
        null;
    const title_at = skipSpace(text, at, true);
    if (title_at == at or title_at >= text.len) return without;
    const close: u8 = switch (text[title_at]) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return without,
    };
    at = title_at + 1;
    while (at < text.len and text[at] != close) : (at += 1) {
        if (close == ')' and text[at] == '(') return without;
        if (text[at] == '\\') at += 1;
    }
    if (at >= text.len) return without;
    const title = text[title_at + 1 .. at];
    const end = skipSpace(text, at + 1, false);
    if (end < text.len and text[end] != '\n') return without;
    return .{ .label = label, .url = url, .title = title, .end = end };
}

/// Past the spaces and tabs at `at`, and one line ending among them where `newline`.
fn skipSpace(text: []const u8, from: usize, newline: bool) usize {
    var at = from;
    var seen = false;
    while (at < text.len) : (at += 1) {
        switch (text[at]) {
            ' ', '\t' => {},
            '\n' => {
                if (!newline or seen) break;
                seen = true;
            },
            else => break,
        }
    }
    return at;
}
