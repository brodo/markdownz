//! TODO: Support UTF-8 properly, all checks atm assume ascii encoding

const std = @import("std");
const Blocks = @import("Blocks.zig");
const max_nesting_depth = 128;

pub const Node = union(enum) {
    /// An ATX or setext heading. It holds the blocks after it up to the next heading of its level
    /// or above, in the document, in a block quote and in a list's element alike.
    heading: struct {
        /// \# Heading {**custom-id**}
        id: ?[]const u8,
        level: u8,
        text: []Section,
        parent: ?*Node,
        children: std.ArrayList(*Node),
    },
    list: List,
    /// A fenced or an indented code block. Its lines are as written, without what the indent of
    /// the opening fence, or the four columns of an indented block, take from each.
    code_block: struct {
        /// The first word of the info string, as written.
        language: []const u8,
        /// What follows the opening fence, without the spaces around it, as written; empty for an
        /// indented block.
        info: []const u8,
        /// The indent of the opening fence.
        initial_indentation: usize,
        /// The length of the opening fence; 0 for an indented block.
        fence_len: usize,
        lines: std.ArrayList([]const u8),
        /// Whether a closing fence ends the block; an indented block is always closed.
        closed: bool,
    },
    /// A paragraph. Its lines, without the spaces that start them, are joined by line feeds, and
    /// the spaces that end the last are left out.
    text: []Section,
    horizontal_rule: void,
    block_quote: std.ArrayList(*Node),
    table: []Column,
    // TODO: All the bellow need to be implemented
    footnote: []Section,
    /// > [!x]
    /// >
    alert: void,
    /// ::: x
    ///
    /// :::
    container: void,
    /// An HTML block, as CommonMark's seven kinds of it start and end: its lines as written.
    html_block: struct {
        /// CommonMark's kind, 1 to 7, which says where the block ends.
        kind: u3,
        lines: std.ArrayList([]const u8),
        /// Whether what its kind ends at ends it: a line that holds its end for the first five,
        /// a blank line for the sixth and seventh.
        closed: bool,
    },
    /// A link reference definition: `[label]: destination "title"`, which starts a paragraph and
    /// may run over lines. Its slices are as written, escapes and all, with a line feed where a
    /// line ends; `title` is empty where it has none.
    link_definition: struct {
        label: []const u8,
        url: []const u8,
        title: []const u8,
    },

    pub const List = struct {
        elements: std.ArrayList(*Element),
        marker: Marker,
        /// Whether no blank line parts two of its elements, or two blocks of one, as CommonMark has
        /// a tight list: its paragraphs are then drawn without the space around them.
        tight: bool,

        pub const Marker = union(enum) {
            /// `-`, `+` or `*`.
            bullet: u8,
            ordered: struct {
                /// The number of the first element; those after it count on from it.
                start: usize,
                /// `.` or `)`.
                delimiter: u8,
            },
        };
    };

    pub const Element = struct {
        /// The blocks the element holds.
        children: std.ArrayList(*Node),
        /// Whether a task of GitHub's is done, `[x]` or `[X]`, or not, `[ ]`, where its first
        /// paragraph starts with one; null for an element that is no task.
        task: ?bool,
    };

    pub const Section = union(enum) {
        default: []const u8,
        code: []const u8,
        // This is just to make the matching logic easier
        bold_italic: []Section,
        bold: []Section,
        italic: []Section,
        underline: []Section,
        strike_through: []Section,
        highlight: []Section,
        subscript: []Section,
        superscript: []Section,
        emoji_shortcode: []const u8,
        /// Only present if `typographic_parsing` is enabled
        typographic: []const u8,
        link: struct {
            title: []Section,
            hover_text: []const u8,
            url: []const u8,
        },
        image: struct {
            alt_text: []Section,
            hover_text: []const u8,
            path: []const u8,
            /// Only available when image is embedded with `<img>` html tag
            size: ?struct {
                width: u32,
                height: u32,
            },
        },
    };

    pub const Column = struct {
        alignment: Alignment,
        header: []Section,
        values: [][]Section,

        /// `none` for a delimiter cell without a colon, like `---`.
        pub const Alignment = Blocks.Alignment;
    };
};

pub const Options = struct {
    mode: enum(u1) {
        /// Allow padding on contained elements
        loose,
        /// No padding strictly enforced in places like image urls
        strict,
    } = .loose,
    /// Parse `__text__` as an `underline` node
    underline_extension: bool = false,
};

/// Parses `buffer` into a list of nodes, its blocks as CommonMark 0.31.2 reads them, with the
/// tables and tasks of GitHub's extensions. Malformed markdown is kept as text, so only
/// allocation fails. Allocations are not freed individually, so pass an arena. The result
/// references `buffer`.
pub fn parse(arena: std.mem.Allocator, buffer: []const u8, options: Options) error{OutOfMemory}![]*Node {
    const from: usize = if (std.mem.startsWith(u8, buffer, "\xEF\xBB\xBF")) 3 else 0;
    var builder: Builder = .{
        .arena = arena,
        .tree = try Blocks.parse(arena, buffer, from, max_nesting_depth),
        .options = options,
    };
    var nodes = try builder.blocks(0);
    return nodes.toOwnedSlice(arena);
}

/// Where a node starts and ends in the buffer `parse` read, as byte offsets into it. It runs from
/// where the markers of the containers it is in end on its first line, which is the start of the
/// line for a node of the document's, to the end of its last line, without the line's ending. A
/// heading's children are not in its source, and a list's elements are in the list's.
pub const Source = struct { start: usize, end: usize };

/// The source of a node `parse` made; a node made otherwise has none.
pub fn sourceOf(node: *const Node) Source {
    const located: *const Located(Node) = @alignCast(@fieldParentPtr("value", node));
    return located.source;
}

/// The source of a list's element `parse` made: from its marker's line, its indent and all, to
/// the last line of what it holds.
pub fn elementSourceOf(element: *const Node.Element) Source {
    const located: *const Located(Node.Element) = @alignCast(@fieldParentPtr("value", element));
    return located.source;
}

fn Located(comptime T: type) type {
    return struct { value: T, source: Source };
}

/// Makes nodes of the blocks `Blocks.parse` read.
const Builder = struct {
    arena: std.mem.Allocator,
    tree: Blocks.Tree,
    options: Options,

    fn create(b: *Builder, value: Node, start: usize, end: usize) error{OutOfMemory}!*Node {
        const located = try b.arena.create(Located(Node));
        located.* = .{ .value = value, .source = .{ .start = start, .end = end } };
        return &located.value;
    }

    /// The end of the last line of a block or of what it holds.
    fn endOf(b: *Builder, id: u32) usize {
        return b.tree.line_ends[b.tree.lastLine(id)];
    }

    /// The nodes of the blocks the container `id` holds, in sections under their headings.
    fn blocks(b: *Builder, id: u32) error{OutOfMemory}!std.ArrayList(*Node) {
        var out: std.ArrayList(*Node) = .empty;
        for (b.tree.node(id).children.items) |child| try b.append(&out, child);
        return sectioned(b.arena, out.items);
    }

    fn append(b: *Builder, out: *std.ArrayList(*Node), id: u32) error{OutOfMemory}!void {
        const block = b.tree.node(id);
        const end = b.endOf(id);
        const node: *Node = switch (block.kind) {
            .paragraph => return b.paragraph(out, id, 0),
            .heading => if (block.setext) return b.paragraph(out, id, 0) else heading: {
                const line = atxText(block.lines.items[0].text);
                const brace = std.mem.findScalarLast(u8, line, '{');
                const has_id = brace != null and line.len > 1 and line[line.len - 1] == '}';
                const text = if (has_id) std.mem.trimEnd(u8, line[0..brace.?], " \t") else line;
                break :heading try b.create(.{ .heading = .{
                    .id = if (has_id) line[brace.? + 1 .. line.len - 1] else null,
                    .level = block.level,
                    .text = try b.inlines(text),
                    .parent = null,
                    .children = .empty,
                } }, block.start, end);
            },
            .rule => try b.create(.horizontal_rule, block.start, end),
            .fenced_code, .indented_code => code: {
                const fenced = block.kind == .fenced_code;
                const info = block.info;
                break :code try b.create(.{ .code_block = .{
                    .language = info[0 .. std.mem.findAny(u8, info, " \t") orelse info.len],
                    .info = info,
                    .initial_indentation = if (fenced) block.fence.offset else 0,
                    .fence_len = if (fenced) block.fence.len else 0,
                    .lines = try b.lines(block.lines.items),
                    .closed = !fenced or block.ended,
                } }, block.start, end);
            },
            .html => try b.create(.{ .html_block = .{
                .kind = block.html_kind,
                .lines = try b.lines(block.lines.items),
                .closed = block.ended,
            } }, block.start, end),
            .quote => try b.create(.{ .block_quote = try b.blocks(id) }, block.start, end),
            .list => try b.create(.{ .list = try b.list(id) }, block.start, end),
            .table => try b.create(.{ .table = try b.table(block.lines.items) }, block.start, end),
            .document, .item => unreachable,
        };
        try out.append(b.arena, node);
    }

    fn lines(b: *Builder, from: []const Blocks.Line) error{OutOfMemory}!std.ArrayList([]const u8) {
        var out: std.ArrayList([]const u8) = try .initCapacity(b.arena, from.len);
        for (from) |line| out.appendAssumeCapacity(line.text);
        return out;
    }

    fn inlines(b: *Builder, text: []const u8) error{OutOfMemory}![]Node.Section {
        return Inlines.parseLineText(b.arena, text, b.options);
    }

    /// The nodes of a paragraph, or of a setext heading: the link reference definitions it starts
    /// with, and what is left of it, where anything is. `skip` bytes of its text are left out
    /// first, as a task's marker is.
    fn paragraph(b: *Builder, out: *std.ArrayList(*Node), id: u32, skip: usize) error{OutOfMemory}!void {
        const block = b.tree.node(id);
        const held = block.lines.items;
        const text = try Blocks.content(b.arena, held);
        var at = skip;
        var line: usize = 0;
        if (skip == 0) while (at < text.len) {
            const definition = Blocks.parseDefinition(text[at..]) orelse break;
            const count = std.mem.count(u8, text[at .. at + definition.end], "\n") + 1;
            const start = if (line == 0) block.start else held[line].start;
            try out.append(b.arena, try b.create(.{ .link_definition = .{
                .label = definition.label,
                .url = definition.url,
                .title = definition.title,
            } }, start, b.tree.line_ends[held[line + count - 1].index]));
            line += count;
            at += definition.end + 1;
        };
        if (line == held.len) return;
        const body = std.mem.trim(u8, text[@min(at, text.len)..], " \t\n");
        if (body.len == 0) return;
        const start = if (line == 0) block.start else held[line].start;
        const sections = try b.inlines(body);
        const node: Node = if (block.kind == .heading) .{ .heading = .{
            .id = null,
            .level = block.level,
            .text = sections,
            .parent = null,
            .children = .empty,
        } } else .{ .text = sections };
        try out.append(b.arena, try b.create(node, start, b.tree.line_ends[block.last_line]));
    }

    fn list(b: *Builder, id: u32) error{OutOfMemory}!Node.List {
        const block = b.tree.node(id);
        const items = block.children.items;
        var elements: std.ArrayList(*Node.Element) = try .initCapacity(b.arena, items.len);
        for (items) |item| elements.appendAssumeCapacity(try b.element(item));
        const data = block.list;
        return .{
            .elements = elements,
            .marker = if (data.ordered)
                .{ .ordered = .{ .start = data.start, .delimiter = data.char } }
            else
                .{ .bullet = data.char },
            .tight = b.tight(id),
        };
    }

    fn element(b: *Builder, id: u32) error{OutOfMemory}!*Node.Element {
        const item = b.tree.node(id);
        var children: std.ArrayList(*Node) = .empty;
        var task: ?bool = null;
        for (item.children.items, 0..) |child, i| {
            const first = b.tree.node(child);
            if (i == 0 and first.kind == .paragraph) {
                const text = std.mem.trimStart(u8, first.lines.items[0].text, " \t");
                if (taskMarker(text)) |marker| {
                    task = marker.done;
                    try b.paragraph(&children, child, marker.len);
                    continue;
                }
            }
            try b.append(&children, child);
        }
        const located = try b.arena.create(Located(Node.Element));
        located.* = .{
            .value = .{ .children = try sectioned(b.arena, children.items), .task = task },
            .source = .{ .start = item.start, .end = b.endOf(id) },
        };
        return &located.value;
    }

    /// Whether no blank line parts two items of a list, or two blocks of an item.
    fn tight(b: *Builder, id: u32) bool {
        const items = b.tree.node(id).children.items;
        for (items, 0..) |item, i| {
            if (i + 1 < items.len and b.tree.lastLine(item) + 1 < b.tree.node(items[i + 1]).first_line) return false;
            const children = b.tree.node(item).children.items;
            if (children.len < 2) continue;
            for (children[0 .. children.len - 1], children[1..]) |child, next| {
                if (b.tree.lastLine(child) + 1 < b.tree.node(next).first_line) return false;
            }
        }
        return true;
    }

    /// The columns of a table, whose lines are its header, its delimiter row and its rows. A row
    /// with fewer cells than the header has empty ones, and what it has more is left out.
    fn table(b: *Builder, held: []const Blocks.Line) error{OutOfMemory}![]Node.Column {
        const header = try Blocks.cells(b.arena, held[0].text);
        const delimiters = try Blocks.cells(b.arena, held[1].text);
        const rows = held[2..];
        const columns = try b.arena.alloc(Node.Column, delimiters.len);
        for (columns, header, delimiters) |*column, text, delimiter| column.* = .{
            .alignment = Blocks.alignment(delimiter).?,
            .header = try b.cell(text),
            .values = try b.arena.alloc([]Node.Section, rows.len),
        };
        for (rows, 0..) |row, r| {
            const cells = try Blocks.cells(b.arena, row.text);
            for (columns, 0..) |*column, c| {
                column.values[r] = if (c < cells.len) try b.cell(cells[c]) else &.{};
            }
        }
        return columns;
    }

    /// A table's cell, each `\|` in it a pipe.
    fn cell(b: *Builder, text: []const u8) error{OutOfMemory}![]Node.Section {
        if (std.mem.find(u8, text, "\\|") == null) return b.inlines(text);
        const unpiped = try b.arena.alloc(u8, text.len - std.mem.count(u8, text, "\\|"));
        _ = std.mem.replace(u8, text, "\\|", "|", unpiped);
        return b.inlines(unpiped);
    }
};

/// `nodes` in sections: each heading holds the nodes after it up to the next heading of its level
/// or above.
fn sectioned(arena: std.mem.Allocator, nodes: []const *Node) error{OutOfMemory}!std.ArrayList(*Node) {
    var out: std.ArrayList(*Node) = .empty;
    var last_heading: ?*Node = null;
    for (nodes) |node| {
        if (node.* == .heading) {
            const parent = parentHeading(last_heading, node.heading.level);
            node.heading.parent = parent;
            if (parent) |p| try p.heading.children.append(arena, node) else try out.append(arena, node);
            last_heading = node;
        } else if (last_heading) |heading| {
            try heading.heading.children.append(arena, node);
        } else try out.append(arena, node);
    }
    return out;
}

/// The heading a heading of `level` after `previous` is in.
fn parentHeading(previous: ?*Node, level: u8) ?*Node {
    var n = previous orelse return null;
    while (n.heading.level >= level) n = n.heading.parent orelse return null;
    return n;
}

/// An ATX heading's text, without its closing `#`s.
fn atxText(line: []const u8) []const u8 {
    const text = std.mem.trim(u8, line, " \t");
    const closing = std.mem.trimEnd(u8, text, "#");
    if (closing.len == 0) return "";
    const last = closing[closing.len - 1];
    if (last == ' ' or last == '\t') return std.mem.trimEnd(u8, closing, " \t");
    return text;
}

/// A task's marker at the start of an element's first paragraph: `[ ]`, `[x]` or `[X]`, then a
/// space, a tab or the line's end. Its length takes the spaces after it.
fn taskMarker(text: []const u8) ?struct { done: bool, len: usize } {
    if (text.len < 3 or text[0] != '[' or text[2] != ']') return null;
    const done = switch (text[1]) {
        ' ' => false,
        'x', 'X' => true,
        else => return null,
    };
    if (text.len > 3 and text[3] != ' ' and text[3] != '\t' and text[3] != '\n') return null;
    var len: usize = 3;
    while (len < text.len and (text[len] == ' ' or text[len] == '\t' or text[len] == '\n')) len += 1;
    return .{ .done = done, .len = len };
}

// Tests. A text's blocks are compared as a line each, two spaces deeper for what a container
// holds: `p: text`, `h1: text`, `hr`, `code(info): lines`, `html: lines`, `def [label]: url
// "title"`, `quote`, `list - tight` or `list 1. loose` with an `item`, `item [ ]` or `item [x]` for
// each element, and `table` with its alignments (`-` none, `<` left, `=` centre, `>` right), then
// its rows. A line feed in a text is `\n`; a heading's children follow it as its siblings.

fn writeEscaped(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| if (c == '\n') try w.writeAll("\\n") else try w.writeByte(c);
}

fn writePlain(w: *std.Io.Writer, sections: []const Node.Section) !void {
    for (sections) |section| switch (section) {
        .default, .typographic => |text| try writeEscaped(w, text),
        .code => |text| {
            try w.writeByte('`');
            try writeEscaped(w, text);
            try w.writeByte('`');
        },
        .emoji_shortcode => |name| try w.print(":{s}:", .{name}),
        .bold_italic, .bold, .italic, .underline, .strike_through, .highlight, .subscript, .superscript => |nested| {
            try writePlain(w, nested);
        },
        .link => |link| try writePlain(w, link.title),
        .image => |image| try writePlain(w, image.alt_text),
    };
}

fn writeLines(w: *std.Io.Writer, lines: []const []const u8) !void {
    if (lines.len > 0) try w.writeAll(": ");
    for (lines, 0..) |line, i| {
        if (i > 0) try w.writeAll("\\n");
        try w.writeAll(line);
    }
}

fn writeBlocks(w: *std.Io.Writer, nodes: []const *Node, depth: usize) !void {
    for (nodes) |node| {
        try w.splatByteAll(' ', depth * 2);
        switch (node.*) {
            .text => |sections| {
                try w.writeAll("p: ");
                try writePlain(w, sections);
            },
            .heading => |heading| {
                try w.print("h{d}", .{heading.level});
                if (heading.text.len > 0) try w.writeAll(": ");
                try writePlain(w, heading.text);
                if (heading.id) |id| try w.print(" {{{s}}}", .{id});
            },
            .horizontal_rule => try w.writeAll("hr"),
            .code_block => |code| {
                try w.writeAll("code");
                if (code.info.len > 0) try w.print("({s})", .{code.info});
                try writeLines(w, code.lines.items);
            },
            .html_block => |html| {
                try w.writeAll("html");
                try writeLines(w, html.lines.items);
            },
            .link_definition => |definition| {
                try w.writeAll("def [");
                try writeEscaped(w, definition.label);
                try w.writeAll("]: ");
                try writeEscaped(w, definition.url);
                if (definition.title.len > 0) {
                    try w.writeAll(" \"");
                    try writeEscaped(w, definition.title);
                    try w.writeByte('"');
                }
            },
            .block_quote => |quote| {
                try w.writeAll("quote\n");
                try writeBlocks(w, quote.items, depth + 1);
                continue;
            },
            .list => |list| {
                switch (list.marker) {
                    .bullet => |char| try w.print("list {c}", .{char}),
                    .ordered => |ordered| try w.print("list {d}{c}", .{ ordered.start, ordered.delimiter }),
                }
                try w.writeAll(if (list.tight) " tight\n" else " loose\n");
                for (list.elements.items) |element| {
                    try w.splatByteAll(' ', depth * 2 + 2);
                    try w.writeAll("item");
                    if (element.task) |done| try w.writeAll(if (done) " [x]" else " [ ]");
                    try w.writeByte('\n');
                    try writeBlocks(w, element.children.items, depth + 2);
                }
                continue;
            },
            .table => |columns| {
                try w.writeAll("table ");
                for (columns, 0..) |column, i| {
                    if (i > 0) try w.writeByte(',');
                    try w.writeByte(switch (column.alignment) {
                        .none => '-',
                        .left => '<',
                        .center => '=',
                        .right => '>',
                    });
                }
                try w.writeByte('\n');
                for (0..columns[0].values.len + 1) |row| {
                    try w.splatByteAll(' ', depth * 2 + 2);
                    try w.writeByte('|');
                    for (columns) |column| {
                        try w.writeByte(' ');
                        try writePlain(w, if (row == 0) column.header else column.values[row - 1]);
                        try w.writeAll(" |");
                    }
                    try w.writeByte('\n');
                }
                continue;
            },
            .footnote, .alert, .container => try w.writeAll(@tagName(node.*)),
        }
        try w.writeByte('\n');
        if (node.* == .heading) try writeBlocks(w, node.heading.children.items, depth);
    }
}

const Case = struct { []const u8, []const u8 };

/// Parses each case's text and compares its blocks, after the text, so that a difference names
/// the case.
fn expectBlocks(cases: []const Case) !void {
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const text, const expected = case;
        const nodes = try parse(arena.allocator(), text, .{});
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try out.writer.print("read: {s}\n", .{text});
        const head = out.written().len;
        try writeBlocks(&out.writer, nodes, 0);
        const want = try std.mem.concat(arena.allocator(), u8, &.{ out.written()[0..head], expected });
        try std.testing.expectEqualStrings(want, out.written());
    }
}

test "tabs" {
    try expectBlocks(&.{
        .{ "\tfoo\tbaz\t\tbim", "code: foo\tbaz\t\tbim\n" },
        .{ "  \tfoo\tbaz\t\tbim", "code: foo\tbaz\t\tbim\n" },
        .{ "    a\ta\n    ὐ\ta", "code: a\ta\\nὐ\ta\n" },
        .{ "  - foo\n\n\tbar", "list - loose\n  item\n    p: foo\n    p: bar\n" },
        .{ "- foo\n\n\t\tbar", "list - loose\n  item\n    p: foo\n    code:   bar\n" },
        .{ ">\t\tfoo", "quote\n  code:   foo\n" },
        .{ "    foo\n\tbar", "code: foo\\nbar\n" },
        .{
            " - foo\n   - bar\n\t - baz",
            "list - tight\n  item\n    p: foo\n    list - tight\n      item\n        p: bar\n" ++
                "        list - tight\n          item\n            p: baz\n",
        },
        .{ "#\tFoo", "h1: Foo\n" },
        .{ "*\t*\t*\t", "hr\n" },
    });
}

test "thematic breaks" {
    try expectBlocks(&.{
        .{ "***\n---\n___", "hr\nhr\nhr\n" },
        .{ "+++", "p: +++\n" },
        .{ "===", "p: ===\n" },
        .{ "--\n**\n__", "p: --\\n**\\n__\n" },
        .{ " ***\n  ***\n   ***", "hr\nhr\nhr\n" },
        .{ "    ***", "code: ***\n" },
        .{ "Foo\n    ***", "p: Foo\\n***\n" },
        .{ "_____________________________________", "hr\n" },
        .{ " - - -", "hr\n" },
        .{ " **  * ** * ** * **", "hr\n" },
        .{ "-     -      -      -", "hr\n" },
        .{ "- - - -    ", "hr\n" },
        .{ "_ _ _ _ a\n\na------\n\n---a---", "p: _ _ _ _ a\np: a------\np: ---a---\n" },
        .{ "- foo\n***\n- bar", "list - tight\n  item\n    p: foo\nhr\nlist - tight\n  item\n    p: bar\n" },
        .{ "Foo\n***\nbar", "p: Foo\nhr\np: bar\n" },
        .{ "Foo\n---\nbar", "h2: Foo\np: bar\n" },
        .{ "* Foo\n* * *\n* Bar", "list * tight\n  item\n    p: Foo\nhr\nlist * tight\n  item\n    p: Bar\n" },
    });
}

test "ATX headings" {
    try expectBlocks(&.{
        .{
            "# foo\n## foo\n### foo\n#### foo\n##### foo\n###### foo",
            "h1: foo\nh2: foo\nh3: foo\nh4: foo\nh5: foo\nh6: foo\n",
        },
        .{ "####### foo", "p: ####### foo\n" },
        .{ "#5 bolt\n\n#hashtag", "p: #5 bolt\np: #hashtag\n" },
        .{ "#                  foo                     ", "h1: foo\n" },
        .{ " ### foo\n  ## foo\n   # foo", "h3: foo\nh2: foo\nh1: foo\n" },
        .{ "    # foo", "code: # foo\n" },
        .{ "foo\n    # bar", "p: foo\\n# bar\n" },
        .{ "## foo ##\n  ###   bar    ###", "h2: foo\nh3: bar\n" },
        .{ "# foo ##################################\n##### foo ##", "h1: foo\nh5: foo\n" },
        .{ "### foo ###     ", "h3: foo\n" },
        .{ "### foo ### b", "h3: foo ### b\n" },
        .{ "# foo#", "h1: foo#\n" },
        .{ "****\n## foo\n****", "hr\nh2: foo\nhr\n" },
        .{ "Foo bar\n# baz\nBar foo", "p: Foo bar\nh1: baz\np: Bar foo\n" },
        .{ "## \n#\n### ###", "h2\nh1\nh3\n" },
        .{ "# a {x}\n## b {y} ##", "h1: a {x}\nh2: b {y}\n" },
    });
}

test "setext headings" {
    try expectBlocks(&.{
        .{ "Foo bar\n=========\n\nFoo bar\n---------", "h1: Foo bar\nh2: Foo bar\n" },
        .{ "Foo bar\nbaz\n====", "h1: Foo bar\\nbaz\n" },
        .{ "  Foo bar\nbaz\t\n====", "h1: Foo bar\\nbaz\n" },
        .{ "Foo\n-------------------------\n\nFoo\n=", "h2: Foo\nh1: Foo\n" },
        .{ "   Foo\n---\n\n  Foo\n-----\n\n  Foo\n  ===", "h2: Foo\nh2: Foo\nh1: Foo\n" },
        .{ "    Foo\n    ---\n\n    Foo\n---", "code: Foo\\n---\\n\\nFoo\nhr\n" },
        .{ "Foo\n   ----      ", "h2: Foo\n" },
        .{ "Foo\n    ---", "p: Foo\\n---\n" },
        .{ "Foo\n= =\n\nFoo\n--- -", "p: Foo\\n= =\np: Foo\nhr\n" },
        .{ "Foo  \n-----", "h2: Foo\n" },
        .{ "> Foo\n---", "quote\n  p: Foo\nhr\n" },
        .{ "> foo\nbar\n===", "quote\n  p: foo\\nbar\\n===\n" },
        .{ "- Foo\n---", "list - tight\n  item\n    p: Foo\nhr\n" },
        .{ "Foo\nBar\n---", "h2: Foo\\nBar\n" },
        .{ "---\nFoo\n---\nBar\n---\nBaz", "hr\nh2: Foo\nh2: Bar\np: Baz\n" },
        .{ "\n====", "p: ====\n" },
        .{ "---\n---", "hr\nhr\n" },
        .{ "    foo\n---", "code: foo\nhr\n" },
        .{ "> foo\n-----", "quote\n  p: foo\nhr\n" },
        .{ "Foo\n\nbar\n---\nbaz", "p: Foo\nh2: bar\np: baz\n" },
        .{ "Foo\nbar\n\n---\n\nbaz", "p: Foo\\nbar\nhr\np: baz\n" },
        .{ "Foo\nbar\n* * *\nbaz", "p: Foo\\nbar\nhr\np: baz\n" },
    });
}

test "indented code blocks" {
    try expectBlocks(&.{
        .{ "    a simple\n      indented code block", "code: a simple\\n  indented code block\n" },
        .{ "  - foo\n\n    bar", "list - loose\n  item\n    p: foo\n    p: bar\n" },
        .{
            "1.  foo\n\n    - bar",
            "list 1. loose\n  item\n    p: foo\n    list - tight\n      item\n        p: bar\n",
        },
        .{ "    <a/>\n    *hi*\n\n    - one", "code: <a/>\\n*hi*\\n\\n- one\n" },
        .{ "    chunk1\n\n    chunk2\n  \n \n \n    chunk3", "code: chunk1\\n\\nchunk2\\n\\n\\n\\nchunk3\n" },
        .{ "    chunk1\n      \n      chunk2", "code: chunk1\\n  \\n  chunk2\n" },
        .{ "Foo\n    bar", "p: Foo\\nbar\n" },
        .{ "    foo\nbar", "code: foo\np: bar\n" },
        .{
            "# Heading\n    foo\nHeading\n------\n    foo\n----",
            "h1: Heading\ncode: foo\nh2: Heading\ncode: foo\nhr\n",
        },
        .{ "        foo\n    bar", "code:     foo\\nbar\n" },
        .{ "\n    \n    foo\n    ", "code: foo\n" },
        .{ "    foo  ", "code: foo  \n" },
    });
}

test "fenced code blocks" {
    try expectBlocks(&.{
        .{ "```\n<\n >\n```", "code: <\\n >\n" },
        .{ "~~~\n<\n >\n~~~", "code: <\\n >\n" },
        .{ "```\naaa\n~~~\n```", "code: aaa\\n~~~\n" },
        .{ "~~~\naaa\n```\n~~~", "code: aaa\\n```\n" },
        .{ "````\naaa\n```\n``````", "code: aaa\\n```\n" },
        .{ "~~~~\naaa\n~~~\n~~~~", "code: aaa\\n~~~\n" },
        .{ "```", "code\n" },
        .{ "`````\n\n```\naaa", "code: \\n```\\naaa\n" },
        .{ "> ```\n> aaa\n\nbbb", "quote\n  code: aaa\np: bbb\n" },
        .{ "```\n\n  \n```", "code: \\n  \n" },
        .{ "```\n```", "code\n" },
        .{ " ```\n aaa\naaa\n```", "code: aaa\\naaa\n" },
        .{ "  ```\naaa\n  aaa\naaa\n  ```", "code: aaa\\naaa\\naaa\n" },
        .{ "   ```\n   aaa\n    aaa\n  aaa\n   ```", "code: aaa\\n aaa\\naaa\n" },
        .{ "    ```\n    aaa\n    ```", "code: ```\\naaa\\n```\n" },
        .{ "```\naaa\n  ```", "code: aaa\n" },
        .{ "   ```\naaa\n  ```", "code: aaa\n" },
        .{ "```\naaa\n    ```", "code: aaa\\n    ```\n" },
        .{ "~~~~~~\naaa\n~~~ ~~", "code: aaa\\n~~~ ~~\n" },
        .{ "foo\n```\nbar\n```\nbaz", "p: foo\ncode: bar\np: baz\n" },
        .{ "foo\n---\n~~~\nbar\n~~~\n# baz", "h2: foo\ncode: bar\nh1: baz\n" },
        .{ "```ruby\ndef foo(x)\n  return 3\nend\n```", "code(ruby): def foo(x)\\n  return 3\\nend\n" },
        .{
            "~~~~    ruby startline=3 $%@#$\ndef foo(x)\n  return 3\nend\n~~~~~~~",
            "code(ruby startline=3 $%@#$): def foo(x)\\n  return 3\\nend\n",
        },
        .{ "````;\n````", "code(;)\n" },
        .{ "~~~ aa ``` ~~~\nfoo\n~~~", "code(aa ``` ~~~): foo\n" },
        .{ "```\n``` aaa\n```", "code: ``` aaa\n" },
    });
}

test "a code block knows its language, its fence and whether it is closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const closed = try parse(arena.allocator(), "  ```zig extra\n  const x = 1;\n   y\n  ```\n", .{});
    const block = closed[0].code_block;
    try std.testing.expectEqualStrings("zig", block.language);
    try std.testing.expectEqualStrings("zig extra", block.info);
    try std.testing.expectEqual(@as(usize, 2), block.initial_indentation);
    try std.testing.expectEqual(@as(usize, 3), block.fence_len);
    try std.testing.expectEqualStrings("const x = 1;", block.lines.items[0]);
    try std.testing.expectEqualStrings(" y", block.lines.items[1]);
    try std.testing.expect(block.closed);

    const open = try parse(arena.allocator(), "~~~text\ncontent", .{});
    try std.testing.expect(!open[0].code_block.closed);
    try std.testing.expectEqual(@as(usize, 3), open[0].code_block.fence_len);

    const indented = try parse(arena.allocator(), "    code", .{});
    try std.testing.expect(indented[0].code_block.closed);
    try std.testing.expectEqual(@as(usize, 0), indented[0].code_block.fence_len);
    try std.testing.expectEqualStrings("", indented[0].code_block.language);
}

test "HTML blocks" {
    try expectBlocks(&.{
        .{
            "<table><tr><td>\n<pre>\n**Hello**,\n\n_world_.\n</pre>\n</td></tr></table>",
            "html: <table><tr><td>\\n<pre>\\n**Hello**,\np: world.\\n</pre>\nhtml: </td></tr></table>\n",
        },
        .{ "<div>\n*hello*\n         <foo><a>", "html: <div>\\n*hello*\\n         <foo><a>\n" },
        .{ "</div>\n*foo*", "html: </div>\\n*foo*\n" },
        .{ "<DIV CLASS=\"foo\">\n\n*Markdown*\n\n</DIV>", "html: <DIV CLASS=\"foo\">\np: Markdown\nhtml: </DIV>\n" },
        .{ "<a href=\"foo\">\n*bar*\n</a>", "html: <a href=\"foo\">\\n*bar*\\n</a>\n" },
        .{ "<!-- foo -->*bar*\n*baz*", "html: <!-- foo -->*bar*\np: baz\n" },
        .{ "Foo\n<div>\nbar\n</div>", "p: Foo\nhtml: <div>\\nbar\\n</div>\n" },
        .{ "<div>\nbar\n</div>\n*foo*", "html: <div>\\nbar\\n</div>\\n*foo*\n" },
        .{ "Foo\n<a href=\"bar\">\nbaz", "p: Foo\\n<a href=\"bar\">\\nbaz\n" },
        .{ "<style\n  type=\"text/css\">\n\nfoo", "html: <style\\n  type=\"text/css\">\\n\\nfoo\n" },
        .{ "<pre>\nfoo\n</pre>\n*bar*", "html: <pre>\\nfoo\\n</pre>\np: bar\n" },
        .{ "  <!-- foo -->\n\n    <!-- foo -->", "html:   <!-- foo -->\ncode: <!-- foo -->\n" },
        .{ "- <div>\n\n  a\n- b", "list - loose\n  item\n    html: <div>\n    p: a\n  item\n    p: b\n" },
    });
}

test "an HTML block knows its kind and whether what its kind ends at ends it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const div = try parse(arena.allocator(), "<div>\n*hello*\n\n*after*\n", .{});
    try std.testing.expectEqual(@as(u3, 6), div[0].html_block.kind);
    try std.testing.expect(div[0].html_block.closed);

    const comment = try parse(arena.allocator(), "<!-- a\n\nb -->*c*\nd\n", .{});
    try std.testing.expectEqual(@as(u3, 2), comment[0].html_block.kind);
    try std.testing.expect(comment[0].html_block.closed);
    try std.testing.expectEqual(@as(usize, 3), comment[0].html_block.lines.items.len);

    const open = try parse(arena.allocator(), "<div>\nx", .{});
    try std.testing.expect(!open[0].html_block.closed);

    for ([_]struct { []const u8, u3 }{
        .{ "<pre>", 1 },
        .{ "<?php", 3 },
        .{ "<!DOCTYPE html>", 4 },
        .{ "<![CDATA[", 5 },
        .{ "</div>", 6 },
        .{ "<a href=\"x\">", 7 },
        .{ "<custom-tag/>", 7 },
    }) |case| {
        const nodes = try parse(arena.allocator(), case[0], .{});
        try std.testing.expectEqual(case[1], nodes[0].html_block.kind);
    }

    // The seventh kind can't interrupt a paragraph, and a tag with text after it starts none.
    try expectBlocks(&.{
        .{ "Foo\n<a href=\"bar\">\nbaz\n", "p: Foo\\n<a href=\"bar\">\\nbaz\n" },
        .{ "<a href=\"x\"> text", "p: <a href=\"x\"> text\n" },
        .{ "    <div>", "code: <div>\n" },
        .{ "<>", "p: <>\n" },
    });
}

test "link reference definitions" {
    try expectBlocks(&.{
        .{ "[foo]: /url \"title\"\n\n[foo]", "def [foo]: /url \"title\"\np: [foo]\n" },
        .{ "   [foo]: \n      /url  \n           'the title'  \n\n[foo]", "def [foo]: /url \"the title\"\np: [foo]\n" },
        .{ "[Foo bar]:\n<my url>\n'title'\n\n[Foo bar]", "def [Foo bar]: my url \"title\"\np: [Foo bar]\n" },
        .{
            "[foo]: /url '\ntitle\nline1\nline2\n'\n\n[foo]",
            "def [foo]: /url \"\\ntitle\\nline1\\nline2\\n\"\np: [foo]\n",
        },
        .{
            "[foo]: /url 'title\n\nwith blank line'\n\n[foo]",
            "p: [foo]: /url 'title\np: with blank line'\np: [foo]\n",
        },
        .{ "[foo]:\n/url\n\n[foo]", "def [foo]: /url\np: [foo]\n" },
        .{ "[foo]:\n\n[foo]", "p: [foo]:\np: [foo]\n" },
        .{ "[foo]: <>\n\n[foo]", "def [foo]: \np: [foo]\n" },
        .{ "[foo]: <bar>(baz)\n\n[foo]", "p: [foo]: <bar>(baz)\np: [foo]\n" },
        .{ "[foo]: /url\\bar\\*baz \"foo\\\"bar\\baz\"", "def [foo]: /url\\bar\\*baz \"foo\\\"bar\\baz\"\n" },
        .{ "[foo]: /url \"title\" ok", "p: [foo]: /url \"title\" ok\n" },
        .{ "[foo]: /url\n\"title\" ok", "def [foo]: /url\np: \"title\" ok\n" },
        .{ "    [foo]: /url \"title\"\n\n[foo]", "code: [foo]: /url \"title\"\np: [foo]\n" },
        .{ "```\n[foo]: /url\n```\n\n[foo]", "code: [foo]: /url\np: [foo]\n" },
        .{ "Foo\n[bar]: /baz\n\n[bar]", "p: Foo\\n[bar]: /baz\np: [bar]\n" },
        .{ "# [Foo]\n[foo]: /url\n> bar", "h1: [Foo]\ndef [foo]: /url\nquote\n  p: bar\n" },
        .{ "[foo]: /url\nbar\n===\n[foo]", "def [foo]: /url\nh1: bar\np: [foo]\n" },
        .{ "[foo]: /url\n===\n[foo]", "def [foo]: /url\np: ===\\n[foo]\n" },
        .{
            "[foo]: /foo-url \"foo\"\n[bar]: /bar-url\n  \"bar\"\n[baz]: /baz-url\n\n[foo],\n[bar],\n[baz]",
            "def [foo]: /foo-url \"foo\"\ndef [bar]: /bar-url \"bar\"\ndef [baz]: /baz-url\n" ++
                "p: [foo],\\n[bar],\\n[baz]\n",
        },
        .{ "[foo]\n\n> [foo]: /url", "p: [foo]\nquote\n  def [foo]: /url\n" },
        .{ "[a]: /u\n[b]: /v\nc", "def [a]: /u\ndef [b]: /v\np: c\n" },
        .{ "[x]:/u (t)", "def [x]: /u \"t\"\n" },
        .{ "[]: /url", "p: []: /url\n" },
        .{ "[ ]: /url", "p: [ ]: /url\n" },
        .{ "[a[b]: /url", "p: [a[b]: /url\n" },
        .{ "[foo] : /url", "p: [foo] : /url\n" },
        .{ "[^1]: a footnote", "p: [^1]: a footnote\n" },
    });
}

test "paragraphs and blank lines" {
    try expectBlocks(&.{
        .{ "aaa\n\nbbb", "p: aaa\np: bbb\n" },
        .{ "aaa\nbbb\n\nccc\nddd", "p: aaa\\nbbb\np: ccc\\nddd\n" },
        .{ "aaa\n\n\nbbb", "p: aaa\np: bbb\n" },
        .{ "  aaa\n bbb", "p: aaa\\nbbb\n" },
        .{ "aaa\n             bbb\n                                       ccc", "p: aaa\\nbbb\\nccc\n" },
        .{ "   aaa\nbbb", "p: aaa\\nbbb\n" },
        .{ "    aaa\nbbb", "code: aaa\np: bbb\n" },
        .{ "aaa     \nbbb     ", "p: aaa     \\nbbb\n" },
        .{ "  \n\naaa\n  \n\n# aaa\n\n  ", "p: aaa\nh1: aaa\n" },
        .{ "a\r\nb\r\n\r\nc\rd", "p: a\\nb\np: c\\nd\n" },
        .{ "", "" },
        .{ "\n\n  \n", "" },
    });
}

test "block quotes" {
    const foo_bar_baz = "quote\n  h1: Foo\n  p: bar\\nbaz\n";
    try expectBlocks(&.{
        .{ "> # Foo\n> bar\n> baz", foo_bar_baz },
        .{ "># Foo\n>bar\n> baz", foo_bar_baz },
        .{ "   > # Foo\n   > bar\n > baz", foo_bar_baz },
        .{ "    > # Foo\n    > bar\n    > baz", "code: > # Foo\\n> bar\\n> baz\n" },
        .{ "> # Foo\n> bar\nbaz", foo_bar_baz },
        .{ "> bar\nbaz\n> foo", "quote\n  p: bar\\nbaz\\nfoo\n" },
        .{ "> foo\n---", "quote\n  p: foo\nhr\n" },
        .{ "> - foo\n- bar", "quote\n  list - tight\n    item\n      p: foo\nlist - tight\n  item\n    p: bar\n" },
        .{ ">     foo\n    bar", "quote\n  code: foo\ncode: bar\n" },
        .{ "> ```\nfoo\n```", "quote\n  code\np: foo\ncode\n" },
        .{ "> foo\n    - bar", "quote\n  p: foo\\n- bar\n" },
        .{ ">", "quote\n" },
        .{ ">\n>  \n> ", "quote\n" },
        .{ ">\n> foo\n>  ", "quote\n  p: foo\n" },
        .{ "> foo\n\n> bar", "quote\n  p: foo\nquote\n  p: bar\n" },
        .{ "> foo\n> bar", "quote\n  p: foo\\nbar\n" },
        .{ "> foo\n>\n> bar", "quote\n  p: foo\n  p: bar\n" },
        .{ "foo\n> bar", "p: foo\nquote\n  p: bar\n" },
        .{ "> aaa\n***\n> bbb", "quote\n  p: aaa\nhr\nquote\n  p: bbb\n" },
        .{ "> bar\nbaz", "quote\n  p: bar\\nbaz\n" },
        .{ "> bar\n\nbaz", "quote\n  p: bar\np: baz\n" },
        .{ "> bar\n>\nbaz", "quote\n  p: bar\np: baz\n" },
        .{ "> > > foo\nbar", "quote\n  quote\n    quote\n      p: foo\\nbar\n" },
        .{ ">>> foo\n> bar\n>>baz", "quote\n  quote\n    quote\n      p: foo\\nbar\\nbaz\n" },
        .{ ">     code\n\n>    not code", "quote\n  code: code\nquote\n  p: not code\n" },
    });
}

test "list items" {
    try expectBlocks(&.{
        .{
            "A paragraph\nwith two lines.\n\n    indented code\n\n> A block quote.",
            "p: A paragraph\\nwith two lines.\ncode: indented code\nquote\n  p: A block quote.\n",
        },
        .{
            "1.  A paragraph\n    with two lines.\n\n        indented code\n\n    > A block quote.",
            "list 1. loose\n  item\n    p: A paragraph\\nwith two lines.\n    code: indented code\n" ++
                "    quote\n      p: A block quote.\n",
        },
        .{ "- one\n\n two", "list - tight\n  item\n    p: one\np: two\n" },
        .{ "- one\n\n  two", "list - loose\n  item\n    p: one\n    p: two\n" },
        .{ " -    one\n\n     two", "list - tight\n  item\n    p: one\ncode:  two\n" },
        .{ " -    one\n\n      two", "list - loose\n  item\n    p: one\n    p: two\n" },
        .{
            "   > > 1.  one\n>>\n>>     two",
            "quote\n  quote\n    list 1. loose\n      item\n        p: one\n        p: two\n",
        },
        .{ ">>- one\n>>\n  >  > two", "quote\n  quote\n    list - tight\n      item\n        p: one\n    p: two\n" },
        .{ "-one\n\n2.two", "p: -one\np: 2.two\n" },
        .{ "- foo\n\n\n  bar", "list - loose\n  item\n    p: foo\n    p: bar\n" },
        .{
            "1.  foo\n\n    ```\n    bar\n    ```\n\n    baz\n\n    > bam",
            "list 1. loose\n  item\n    p: foo\n    code: bar\n    p: baz\n    quote\n      p: bam\n",
        },
        .{ "- Foo\n\n      bar\n\n\n      baz", "list - loose\n  item\n    p: Foo\n    code: bar\\n\\n\\nbaz\n" },
        .{ "123456789. ok", "list 123456789. tight\n  item\n    p: ok\n" },
        .{ "1234567890. not ok", "p: 1234567890. not ok\n" },
        .{ "0. ok", "list 0. tight\n  item\n    p: ok\n" },
        .{ "003. ok", "list 3. tight\n  item\n    p: ok\n" },
        .{ "-1. not ok", "p: -1. not ok\n" },
        .{ "- foo\n\n      bar", "list - loose\n  item\n    p: foo\n    code: bar\n" },
        .{ "  10.  foo\n\n           bar", "list 10. loose\n  item\n    p: foo\n    code: bar\n" },
        .{ "   foo\n\nbar", "p: foo\np: bar\n" },
        .{ "-    foo\n\n  bar", "list - tight\n  item\n    p: foo\np: bar\n" },
        .{ "-  foo\n\n   bar", "list - loose\n  item\n    p: foo\n    p: bar\n" },
        .{
            "-\n  foo\n-\n  ```\n  bar\n  ```\n-\n      baz",
            "list - tight\n  item\n    p: foo\n  item\n    code: bar\n  item\n    code: baz\n",
        },
        .{ "-   \n  foo", "list - tight\n  item\n    p: foo\n" },
        .{ "-\n\n  foo", "list - tight\n  item\np: foo\n" },
        .{ "- foo\n-\n- bar", "list - tight\n  item\n    p: foo\n  item\n  item\n    p: bar\n" },
        .{ "- foo\n-   \n- bar", "list - tight\n  item\n    p: foo\n  item\n  item\n    p: bar\n" },
        .{ "1. foo\n2.\n3. bar", "list 1. tight\n  item\n    p: foo\n  item\n  item\n    p: bar\n" },
        .{ "*", "list * tight\n  item\n" },
        .{ "foo\n*\n\nfoo\n1.", "p: foo\\n*\np: foo\\n1.\n" },
        .{ " 1.  A paragraph\n     with two lines.", "list 1. tight\n  item\n    p: A paragraph\\nwith two lines.\n" },
        .{
            "- foo\n  - bar\n    - baz\n      - boo",
            "list - tight\n  item\n    p: foo\n    list - tight\n      item\n        p: bar\n" ++
                "        list - tight\n          item\n            p: baz\n            list - tight\n" ++
                "              item\n                p: boo\n",
        },
        .{
            "- foo\n - bar\n  - baz\n   - boo",
            "list - tight\n  item\n    p: foo\n  item\n    p: bar\n  item\n    p: baz\n  item\n    p: boo\n",
        },
        .{ "10) foo\n    - bar", "list 10) tight\n  item\n    p: foo\n    list - tight\n      item\n        p: bar\n" },
        .{ "10) foo\n   - bar", "list 10) tight\n  item\n    p: foo\nlist - tight\n  item\n    p: bar\n" },
        .{ "- - foo", "list - tight\n  item\n    list - tight\n      item\n        p: foo\n" },
        .{
            "1. - 2. foo",
            "list 1. tight\n  item\n    list - tight\n      item\n        list 2. tight\n" ++
                "          item\n            p: foo\n",
        },
        .{ "- # Foo\n- Bar\n  ---\n  baz", "list - tight\n  item\n    h1: Foo\n  item\n    h2: Bar\n    p: baz\n" },
    });
}

test "lists" {
    try expectBlocks(&.{
        .{
            "- foo\n- bar\n+ baz",
            "list - tight\n  item\n    p: foo\n  item\n    p: bar\nlist + tight\n  item\n    p: baz\n",
        },
        .{
            "1. foo\n2. bar\n3) baz",
            "list 1. tight\n  item\n    p: foo\n  item\n    p: bar\nlist 3) tight\n  item\n    p: baz\n",
        },
        .{ "Foo\n- bar\n- baz", "p: Foo\nlist - tight\n  item\n    p: bar\n  item\n    p: baz\n" },
        .{
            "The number of windows in my house is\n14.  The number of doors is 6.",
            "p: The number of windows in my house is\\n14.  The number of doors is 6.\n",
        },
        .{
            "The number of windows in my house is\n1.  The number of doors is 6.",
            "p: The number of windows in my house is\nlist 1. tight\n  item\n    p: The number of doors is 6.\n",
        },
        .{ "- foo\n\n- bar\n\n\n- baz", "list - loose\n  item\n    p: foo\n  item\n    p: bar\n  item\n    p: baz\n" },
        .{
            "- foo\n  - bar\n    - baz\n\n\n      bim",
            "list - tight\n  item\n    p: foo\n    list - tight\n      item\n        p: bar\n" ++
                "        list - loose\n          item\n            p: baz\n            p: bim\n",
        },
        .{
            "- a\n - b\n  - c\n   - d\n  - e\n - f\n- g",
            "list - tight\n  item\n    p: a\n  item\n    p: b\n  item\n    p: c\n  item\n    p: d\n" ++
                "  item\n    p: e\n  item\n    p: f\n  item\n    p: g\n",
        },
        .{ "1. a\n\n  2. b\n\n   3. c", "list 1. loose\n  item\n    p: a\n  item\n    p: b\n  item\n    p: c\n" },
        .{
            "- a\n - b\n  - c\n   - d\n    - e",
            "list - tight\n  item\n    p: a\n  item\n    p: b\n  item\n    p: c\n  item\n    p: d\\n- e\n",
        },
        .{ "1. a\n\n  2. b\n\n    3. c", "list 1. loose\n  item\n    p: a\n  item\n    p: b\ncode: 3. c\n" },
        .{ "- a\n- b\n\n- c", "list - loose\n  item\n    p: a\n  item\n    p: b\n  item\n    p: c\n" },
        .{ "* a\n*\n\n* c", "list * loose\n  item\n    p: a\n  item\n  item\n    p: c\n" },
        .{ "- a\n- b\n\n  c\n- d", "list - loose\n  item\n    p: a\n  item\n    p: b\n    p: c\n  item\n    p: d\n" },
        .{
            "- a\n- b\n\n  [ref]: /url\n- d",
            "list - loose\n  item\n    p: a\n  item\n    p: b\n    def [ref]: /url\n  item\n    p: d\n",
        },
        .{
            "- a\n- ```\n  b\n\n\n  ```\n- c",
            "list - tight\n  item\n    p: a\n  item\n    code: b\\n\\n\n  item\n    p: c\n",
        },
        .{
            "- a\n  - b\n\n    c\n- d",
            "list - tight\n  item\n    p: a\n    list - loose\n      item\n        p: b\n        p: c\n" ++
                "  item\n    p: d\n",
        },
        .{ "* a\n  > b\n  >\n* c", "list * tight\n  item\n    p: a\n    quote\n      p: b\n  item\n    p: c\n" },
        .{
            "- a\n  > b\n  ```\n  c\n  ```\n- d",
            "list - tight\n  item\n    p: a\n    quote\n      p: b\n    code: c\n  item\n    p: d\n",
        },
        .{ "- a", "list - tight\n  item\n    p: a\n" },
        .{ "- a\n  - b", "list - tight\n  item\n    p: a\n    list - tight\n      item\n        p: b\n" },
        .{ "1. ```\n   foo\n   ```\n\n   bar", "list 1. loose\n  item\n    code: foo\n    p: bar\n" },
        .{
            "* foo\n  * bar\n\n  baz",
            "list * loose\n  item\n    p: foo\n    list * tight\n      item\n        p: bar\n    p: baz\n",
        },
        .{
            "- a\n  - b\n  - c\n\n- d\n  - e\n  - f",
            "list - loose\n  item\n    p: a\n    list - tight\n      item\n        p: b\n      item\n        p: c\n" ++
                "  item\n    p: d\n    list - tight\n      item\n        p: e\n      item\n        p: f\n",
        },
    });
}

test "task list items" {
    try expectBlocks(&.{
        .{ "- [ ] foo\n- [x] bar", "list - tight\n  item [ ]\n    p: foo\n  item [x]\n    p: bar\n" },
        .{ "- [X] bar", "list - tight\n  item [x]\n    p: bar\n" },
        .{
            "- [x] foo\n  - [ ] bar\n  - [x] baz\n- [ ] bim",
            "list - tight\n  item [x]\n    p: foo\n    list - tight\n      item [ ]\n        p: bar\n" ++
                "      item [x]\n        p: baz\n  item [ ]\n    p: bim\n",
        },
        .{ "- [ ]foo", "list - tight\n  item\n    p: [ ]foo\n" },
        .{ "- [a] foo", "list - tight\n  item\n    p: [a] foo\n" },
        .{ "- [\t] foo", "list - tight\n  item\n    p: [\t] foo\n" },
        .{ "> - [ ] a", "quote\n  list - tight\n    item [ ]\n      p: a\n" },
        .{ "1. [ ] a", "list 1. tight\n  item [ ]\n    p: a\n" },
        .{ "- [ ]", "list - tight\n  item [ ]\n" },
        .{ "- [ ]\n  foo", "list - tight\n  item [ ]\n    p: foo\n" },
        .{ "- [x] a\n\n  b", "list - loose\n  item [x]\n    p: a\n    p: b\n" },
        .{ "- \n  [x] a", "list - tight\n  item [x]\n    p: a\n" },
        .{ "- > [x] a", "list - tight\n  item\n    quote\n      p: [x] a\n" },
    });
}

test "tables" {
    try expectBlocks(&.{
        .{ "| foo | bar |\n| --- | --- |\n| baz | bim |", "table -,-\n  | foo | bar |\n  | baz | bim |\n" },
        .{ "| abc | defghi |\n:-: | -----------:\nbar | baz", "table =,>\n  | abc | defghi |\n  | bar | baz |\n" },
        .{
            "| f\\|oo  |\n| ------ |\n| b `\\|` az |\n| b **\\|** im |",
            "table -\n  | f|oo |\n  | b `|` az |\n  | b | im |\n",
        },
        .{
            "| abc | def |\n| --- | --- |\n| bar | baz |\n> bar",
            "table -,-\n  | abc | def |\n  | bar | baz |\nquote\n  p: bar\n",
        },
        .{
            "| abc | def |\n| --- | --- |\n| bar | baz |\nbar\n\nbar",
            "table -,-\n  | abc | def |\n  | bar | baz |\n  | bar |  |\np: bar\n",
        },
        .{ "| abc | def |\n| --- |\n| bar |", "p: | abc | def |\\n| --- |\\n| bar |\n" },
        .{
            "| abc | def |\n| --- | --- |\n| bar |\n| bar | baz | boo |",
            "table -,-\n  | abc | def |\n  | bar |  |\n  | bar | baz |\n",
        },
        .{ "| abc | def |\n| --- | --- |", "table -,-\n  | abc | def |\n" },
        .{ "| a | b | c | d |\n| - | :- | -: | :-: |", "table -,<,>,=\n  | a | b | c | d |\n" },
        .{
            "A | B\n--- | ---\none | two\n# Heading | suffix",
            "table -,-\n  | A | B |\n  | one | two |\nh1: Heading | suffix\n",
        },
        .{
            "- a\n\n  | x |\n  |:--|\n  | y |",
            "list - loose\n  item\n    p: a\n    table <\n      | x |\n      | y |\n",
        },
        .{ "> | x |\n> | - |\n> | y |\n\nz", "quote\n  table -\n    | x |\n    | y |\np: z\n" },
        .{ "| a |\n| - |\n- b", "table -\n  | a |\nlist - tight\n  item\n    p: b\n" },
        .{ "> | x |\n> | - |\n| y |", "quote\n  table -\n    | x |\np: | y |\n" },
        .{ "| a |\n| - |\n2. b", "table -\n  | a |\nlist 2. tight\n  item\n    p: b\n" },
        .{ "| a |\n| - |\n    b", "table -\n  | a |\ncode: b\n" },
        .{ "| a |\n| - |\n|", "table -\n  | a |\np: |\n" },
        .{ "| a |\n| - |\nb\n===", "table -\n  | a |\n  | b |\n  | === |\n" },
        .{ "a\n| x |\n| - |", "p: a\ntable -\n  | x |\n" },
        .{ "a\n:--", "table <\n  | a |\n" },
        .{ "| a |\n---", "h2: | a |\n" },
        .{ "| a |\n| -:- |", "p: | a |\\n| -:- |\n" },
        .{ "- a | b\n  :-- | --", "list - tight\n  item\n    table <,-\n      | a | b |\n" },
        .{ "a | b\n- | -", "p: a | b\nlist - tight\n  item\n    p: | -\n" },
        .{ "left | right\nordinary text", "p: left | right\\nordinary text\n" },
        .{ "A | B\n-:- | ---", "p: A | B\\n-:- | ---\n" },
        .{
            "A | B\n--- | --- | ---\nC | D | E\n--- | --- | ---",
            "p: A | B\\n--- | --- | ---\\nC | D | E\\n--- | --- | ---\n",
        },
        .{ "a\\|b | c\n--- | ---", "table -,-\n  | a|b | c |\n" },
        .{ "a\\\\|b | c\n--- | ---", "table -,-\n  | a\\|b | c |\n" },
    });
}

test "tables pad missing cells, leave out extra ones, and split cells at every pipe not escaped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "A | B\n--- | ---\n| one |\ntwo | value | ignored\n`a|b` | c\n", .{});
    const columns = nodes[0].table;
    try std.testing.expectEqual(@as(usize, 3), columns[0].values.len);
    try expectDefaultSection(columns[0].values[0], "one");
    try std.testing.expectEqual(@as(usize, 0), columns[1].values[0].len);
    try expectDefaultSection(columns[1].values[1], "value");
    // A pipe in a code span parts cells too, as in GitHub's tables.
    try expectDefaultSection(columns[0].values[2], "`a");
    try expectDefaultSection(columns[1].values[2], "b`");
}

test "sections: a heading holds what follows it up to the next heading of its level or above" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "intro\n# one\na\n## two\nb\n### three\n# four\n> # in\n> c\n", .{});
    try std.testing.expectEqual(@as(usize, 3), nodes.len);
    try expectDefaultText(nodes[0], "intro");
    const one = nodes[1].heading;
    try std.testing.expect(one.parent == null);
    try std.testing.expectEqual(@as(usize, 2), one.children.items.len);
    const two = one.children.items[1];
    try std.testing.expect(two.heading.parent == nodes[1]);
    try std.testing.expectEqual(@as(usize, 2), two.heading.children.items.len);
    try std.testing.expect(two.heading.children.items[1].heading.parent == two);
    const four = nodes[2].heading;
    try std.testing.expectEqual(@as(usize, 1), four.children.items.len);
    // A heading in a quote holds what follows it in the quote.
    const quote = four.children.items[0].block_quote.items;
    try std.testing.expectEqual(@as(usize, 1), quote.len);
    try expectDefaultText(quote[0].heading.children.items[0], "c");

    const setext = try parse(arena.allocator(), "# first\nsecond\n===\n", .{});
    try std.testing.expectEqual(@as(usize, 2), setext.len);
    try std.testing.expect(setext[1].heading.parent == null);
}

fn expectSource(buffer: []const u8, source: Source, expected: []const u8) !void {
    try std.testing.expectEqualStrings(expected, buffer[source.start..source.end]);
}

test "each node knows where it starts and ends in the source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const buffer = "\xEF\xBB\xBF# a\r\nb\r\nc\r\n\r\n- d\n\n  e\n  - f\n\n```\nx\n```\n" ++
        "A | B\n--- | ---\n1 | 2\n<div>\ng\n\n[r]: /u\ntitle\n---\n    code\n\n\n";
    const nodes = try parse(arena.allocator(), buffer, .{});
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try expectSource(buffer, sourceOf(nodes[0]), "# a");
    const children = nodes[0].heading.children.items;
    try std.testing.expectEqual(@as(usize, 7), children.len);
    try expectSource(buffer, sourceOf(children[0]), "b\r\nc");
    try expectSource(buffer, sourceOf(children[1]), "- d\n\n  e\n  - f");
    const d = children[1].list.elements.items[0];
    try expectSource(buffer, elementSourceOf(d), "- d\n\n  e\n  - f");
    try expectSource(buffer, sourceOf(d.children.items[0]), "d");
    try expectSource(buffer, sourceOf(d.children.items[1]), "e");
    const f = d.children.items[2];
    try expectSource(buffer, sourceOf(f), "- f");
    try expectSource(buffer, elementSourceOf(f.list.elements.items[0]), "- f");
    try expectSource(buffer, sourceOf(children[2]), "```\nx\n```");
    try expectSource(buffer, sourceOf(children[3]), "A | B\n--- | ---\n1 | 2");
    try expectSource(buffer, sourceOf(children[4]), "<div>\ng");
    try expectSource(buffer, sourceOf(children[5]), "[r]: /u");
    try expectSource(buffer, sourceOf(children[6]), "title\n---");
    try expectSource(buffer, sourceOf(children[6].heading.children.items[0]), "    code");
}

test "a node in a container starts where the container's markers end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const buffer = "> a\n>> b\n> ```\n> c\n> ```\n\n  > - [x] d\n  >   e\n\nf\n| g |\n| - |\n";
    const nodes = try parse(arena.allocator(), buffer, .{});
    try std.testing.expectEqual(@as(usize, 4), nodes.len);
    try expectSource(buffer, sourceOf(nodes[0]), "> a\n>> b\n> ```\n> c\n> ```");
    const items = nodes[0].block_quote.items;
    try expectSource(buffer, sourceOf(items[0]), "a");
    try expectSource(buffer, sourceOf(items[1]), "> b");
    try expectSource(buffer, sourceOf(items[1].block_quote.items[0]), "b");
    try expectSource(buffer, sourceOf(items[2]), "```\n> c\n> ```");
    try expectSource(buffer, sourceOf(nodes[1]), "  > - [x] d\n  >   e");
    const list = nodes[1].block_quote.items[0];
    try expectSource(buffer, sourceOf(list), "- [x] d\n  >   e");
    const element = list.list.elements.items[0];
    try expectSource(buffer, elementSourceOf(element), "- [x] d\n  >   e");
    // A task's marker is in its paragraph's source.
    try expectSource(buffer, sourceOf(element.children.items[0]), "[x] d\n  >   e");
    try expectSource(buffer, sourceOf(nodes[2]), "f");
    try expectSource(buffer, sourceOf(nodes[3]), "| g |\n| - |");
}

test "definitions over lines have the source of their lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const buffer = "[a]:\n  /u\n  'b'\n[c]: /v\nd\ne\n";
    const nodes = try parse(arena.allocator(), buffer, .{});
    try std.testing.expectEqual(@as(usize, 3), nodes.len);
    try expectSource(buffer, sourceOf(nodes[0]), "[a]:\n  /u\n  'b'");
    try expectSource(buffer, sourceOf(nodes[1]), "[c]: /v");
    try expectSource(buffer, sourceOf(nodes[2]), "d\ne");
}

test "plain text and UTF-8 BOM" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "\xEF\xBB\xBFhello", .{});
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try expectDefaultText(nodes[0], "hello");
    try std.testing.expectEqual(@as(usize, 3), sourceOf(nodes[0]).start);
}

test "unclosed links and images are text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    for ([_][]const u8{ "[a", "x [WIP", "![a", "[a](b", "[a]", "[a] (b)", "[\xa4" }) |source| {
        const nodes = try parse(arena.allocator(), source, .{});
        try std.testing.expectEqual(@as(usize, 1), nodes.len);
        try expectTextContent(nodes[0], source);
    }

    const mixed = try parse(arena.allocator(), "[a](b) [c", .{});
    try std.testing.expectEqual(@as(usize, 2), mixed[0].text.len);
    try std.testing.expectEqualStrings("b", mixed[0].text[0].link.url);
    try expectTextContentSections(mixed[0].text[1..], " [c");
}

test "colons in prose are not emoji shortcodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const linked = try parse(arena.allocator(), "Note: see [docs](https://example.com).", .{});
    try std.testing.expectEqual(@as(usize, 0), countSectionTag(linked[0].text, .emoji_shortcode));
    try std.testing.expectEqual(@as(usize, 1), countSectionTag(linked[0].text, .link));

    const prose = [_][]const u8{ "a: b: c", "time 10:30:00", "x :a b: y", "a:smile:b", "x:+1:", "center :-: or :---:" };
    for (prose) |source| {
        const nodes = try parse(arena.allocator(), source, .{});
        try expectTextContent(nodes[0], source);
    }

    const mixed = try parse(arena.allocator(), "Note: :smile: and :+1:", .{});
    try std.testing.expectEqual(@as(usize, 2), countSectionTag(mixed[0].text, .emoji_shortcode));
}

test "style delimiters need text on their inner side" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const plain = [_][]const u8{
        "2 * 3 * 4", "a ** b ** c", "my_var_name and other_var", "a == b == c", "a ~~ b ~~ c", "x_[a](b)",
    };
    for (plain) |source| {
        const nodes = try parse(arena.allocator(), source, .{});
        try std.testing.expectEqual(@as(usize, 0), countSectionTag(nodes[0].text, .italic));
        try std.testing.expectEqual(@as(usize, 0), countSectionTag(nodes[0].text, .bold));
        try std.testing.expectEqual(@as(usize, 0), countSectionTag(nodes[0].text, .highlight));
        try std.testing.expectEqual(@as(usize, 0), countSectionTag(nodes[0].text, .strike_through));
    }

    const linked = try parse(arena.allocator(), "x_[a](b)", .{});
    try std.testing.expectEqual(@as(usize, 1), countSectionTag(linked[0].text, .link));

    // A closer preceded by a space is skipped for the next one.
    const skipped = try parse(arena.allocator(), "*a * b* c", .{});
    try std.testing.expectEqual(@as(usize, 1), countSectionTag(skipped[0].text, .italic));
    try expectTextContentSections(skipped[0].text[0].italic, "a * b");

    const words = try parse(arena.allocator(), "_foo_bar_ and a*b*c", .{});
    try expectTextContentSections(words[0].text[0].italic, "foo_bar");
    try std.testing.expectEqual(@as(usize, 2), countSectionTag(words[0].text, .italic));
}

test "unclosed emphasis and emoji shortcodes are text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    for ([_][]const u8{ "*abc", "x _y", ":abc", "::", "***x**" }) |source| {
        const nodes = try parse(arena.allocator(), source, .{});
        try std.testing.expectEqual(@as(usize, 1), nodes.len);
        try expectTextContent(nodes[0], source);
    }
}

test "link text and urls may contain balanced brackets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "[see [1] here](https://en.wikipedia.org/wiki/Zig_(language))", .{});
    try std.testing.expectEqual(@as(usize, 1), nodes[0].text.len);
    const link = nodes[0].text[0].link;
    try std.testing.expectEqualStrings("https://en.wikipedia.org/wiki/Zig_(language)", link.url);
    try expectTextContentSections(link.title, "see [1] here");
}

test "out of memory while parsing is reported" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var failing: FailOnceAllocator = .{ .parent = arena.allocator(), .fail_index = fail_index };

        const result = parse(failing.allocator(), "x [a](b) ![c](d) y\n\n> - [x] e\n>   f\n\n| g |\n| - |\n", .{});
        if (!failing.failed) {
            const nodes = try result;
            try std.testing.expect(nodes[0].text[1] == .link);
            try std.testing.expect(nodes[0].text[3] == .image);
            break;
        }
        try std.testing.expectError(error.OutOfMemory, result);
    }
}

test "a paragraph's lines are its text, joined by line feeds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "one\n  two  \nthree  \n\nfour\r\nfive\r\n", .{});
    try std.testing.expectEqual(@as(usize, 2), nodes.len);
    try expectDefaultText(nodes[0], "one\ntwo  \nthree");
    try expectDefaultText(nodes[1], "four\nfive");

    // Inlines run over the lines of a paragraph.
    const styled = try parse(arena.allocator(), "a **b\nc** d", .{});
    try expectTextContentSections(styled[0].text[1].bold, "b\nc");
}

test "leading inline backticks remain text nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const single = try parse(arena.allocator(), "`code`\n", .{});
    try std.testing.expect(single[0].text[0] == .code);
    try std.testing.expectEqualStrings("code", single[0].text[0].code);

    const double = try parse(arena.allocator(), "``code`with`ticks``\n", .{});
    try std.testing.expect(double[0].text[0] == .code);
    try std.testing.expectEqualStrings("code`with`ticks", double[0].text[0].code);

    const unmatched = try parse(arena.allocator(), "``unterminated\n", .{});
    try expectDefaultText(unmatched[0], "``unterminated");
}

test "inline emphasis concepts support asterisk and underscore markers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const source = "*italic* _italic_ **bold** __bold__ ***both*** ___both___ ~~strike~~ ==mark== `code` :sparkles:\n";
    const nodes = try parse(arena.allocator(), source, .{});
    const sections = nodes[0].text;
    try expectSectionTag(sections, .italic);
    try std.testing.expectEqual(@as(usize, 2), countSectionTag(sections, .italic));
    try expectSectionTag(sections, .bold);
    try std.testing.expectEqual(@as(usize, 2), countSectionTag(sections, .bold));
    try expectSectionTag(sections, .bold_italic);
    try std.testing.expectEqual(@as(usize, 2), countSectionTag(sections, .bold_italic));
    try expectSectionTag(sections, .strike_through);
    try expectSectionTag(sections, .highlight);
    try expectSectionTag(sections, .code);
    try expectSectionTag(sections, .emoji_shortcode);
}

test "inline styles can nest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "**bold and *italic***", .{});
    try std.testing.expect(nodes[0].text[0] == .bold);
    try expectSectionTag(nodes[0].text[0].bold, .italic);
}

test "underline extension changes double underscore semantics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const bold = try parse(arena.allocator(), "__text__", .{});
    try std.testing.expect(bold[0].text[0] == .bold);

    const underline = try parse(arena.allocator(), "__text__", .{ .underline_extension = true });
    try std.testing.expect(underline[0].text[0] == .underline);

    const asterisks = try parse(arena.allocator(), "**text**", .{ .underline_extension = true });
    try std.testing.expect(asterisks[0].text[0] == .bold);
}

test "links parse title URL and hover text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "before [Zig](https://ziglang.org/ \"home\") after", .{});
    try std.testing.expectEqual(@as(usize, 3), nodes[0].text.len);
    const link = nodes[0].text[1].link;
    try expectDefaultSection(link.title, "Zig");
    try std.testing.expectEqualStrings("https://ziglang.org/", link.url);
    try std.testing.expectEqualStrings("home", link.hover_text);
}

test "links and images can omit hover text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const link_nodes = try parse(arena.allocator(), "[title](/docs)", .{});
    try std.testing.expectEqualStrings("/docs", link_nodes[0].text[0].link.url);
    try std.testing.expectEqual(@as(usize, 0), link_nodes[0].text[0].link.hover_text.len);

    const image_nodes = try parse(arena.allocator(), "![alt](image.png)", .{});
    try std.testing.expectEqualStrings("image.png", image_nodes[0].text[0].image.path);
    try std.testing.expectEqual(@as(usize, 0), image_nodes[0].text[0].image.hover_text.len);
}

test "images parse alt text path and hover text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "![alt **text**](image.png \"preview\")", .{});
    const image = nodes[0].text[0].image;
    try std.testing.expectEqualStrings("image.png", image.path);
    try std.testing.expectEqualStrings("preview", image.hover_text);
    try std.testing.expectEqual(@as(usize, 2), image.alt_text.len);
    try std.testing.expect(image.alt_text[1] == .bold);
    try std.testing.expect(image.size == null);
}

test "loose link mode trims padding while strict mode rejects links and images" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const loose = try parse(arena.allocator(), "[**link**](  /path  ) ![alt](  image.png  )", .{});
    try std.testing.expect(loose[0].text[0] == .link);
    try std.testing.expect(loose[0].text[0].link.title[0] == .bold);
    try std.testing.expectEqualStrings("/path", loose[0].text[0].link.url);
    try std.testing.expect(loose[0].text[2] == .image);
    try std.testing.expectEqualStrings("image.png", loose[0].text[2].image.path);

    const strict = try parse(arena.allocator(), "[link](  /path  ) ![alt](  image.png  )", .{ .mode = .strict });
    try expectDefaultText(strict[0], "[link](  /path  ) ![alt](  image.png  )");
}

test "malformed inline syntax falls back to text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "unclosed **bold and [link](", .{});
    try std.testing.expect(nodes[0].* == .text);
    try std.testing.expect(nodes[0].text.len > 0);
}

test "short marker-like lines do not panic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "#\n-\n1\n=\n>\n", .{});
    try std.testing.expect(nodes.len > 0);
}

test "oversized block markers and list numbers remain safe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const hashes = @as([300]u8, @splat('#')) ++ " heading\n\n";
    const quotes = @as([300]u8, @splat('>')) ++ " quoted\n\n";
    const bullets = comptime bullets: {
        var markers: [600]u8 = undefined;
        for (0..300) |i| markers[2 * i ..][0..2].* = "- ".*;
        break :bullets markers;
    } ++ "item\n\n";
    const number = "999999999999999999999999999999999999. item\n";
    const nodes = try parse(arena.allocator(), hashes ++ quotes ++ bullets ++ number, .{});
    try std.testing.expectEqual(@as(usize, 4), nodes.len);
    try expectDefaultText(nodes[0], hashes[0 .. hashes.len - 2]);
    // Quotes nest as deep as `max_nesting_depth`, and a marker deeper is text.
    var depth: usize = 0;
    var quote = nodes[1];
    while (quote.* == .block_quote) : (depth += 1) quote = quote.block_quote.items[0];
    try std.testing.expectEqual(@as(usize, max_nesting_depth), depth);
    try std.testing.expect(quote.* == .text);
    try std.testing.expect(nodes[2].* == .list);
    try expectDefaultText(nodes[3], number[0 .. number.len - 1]);
}

/// Fails only the allocation at `fail_index`. `std.testing.FailingAllocator`
/// keeps failing after it, which hides a swallowed `error.OutOfMemory`.
const FailOnceAllocator = struct {
    parent: std.mem.Allocator,
    fail_index: usize,
    index: usize = 0,
    failed: bool = false,

    fn allocator(self: *FailOnceAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_index) {
            self.failed = true;
            return null;
        }
        return self.parent.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
    }
};

fn expectDefaultText(node: *Node, expected: []const u8) !void {
    try std.testing.expect(node.* == .text);
    try expectDefaultSection(node.text, expected);
}

fn expectDefaultSection(sections: []Node.Section, expected: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 1), sections.len);
    try std.testing.expect(sections[0] == .default);
    try std.testing.expectEqualStrings(expected, sections[0].default);
}

fn expectTextContent(node: *Node, expected: []const u8) !void {
    try std.testing.expect(node.* == .text);
    try expectTextContentSections(node.text, expected);
}

fn expectTextContentSections(sections: []Node.Section, expected: []const u8) !void {
    var offset: usize = 0;
    for (sections) |section| {
        try std.testing.expect(section == .default);
        const text = section.default;
        try std.testing.expect(offset + text.len <= expected.len);
        try std.testing.expectEqualStrings(expected[offset .. offset + text.len], text);
        offset += text.len;
    }
    try std.testing.expectEqual(expected.len, offset);
}

fn expectSectionTag(sections: []Node.Section, expected: std.meta.Tag(Node.Section)) !void {
    if (countSectionTag(sections, expected) > 0) return;
    return error.TestExpectedEqual;
}

fn countSectionTag(sections: []Node.Section, expected: std.meta.Tag(Node.Section)) usize {
    var count: usize = 0;
    for (sections) |section| {
        if (std.meta.activeTag(section) == expected) count += 1;
    }
    return count;
}

test {
    _ = Blocks;
}

/// The inlines of a paragraph, a heading or a table's cell.
const Inlines = struct {
    fn backtickRunLength(line: []const u8, start: usize) usize {
        var end = start + 1;
        while (end < line.len and line[end] == '`') : (end += 1) {}
        return end - start;
    }

    fn findClosingBackticks(line: []const u8, start: usize, delimiter_len: usize) ?usize {
        var index = start;
        while (index < line.len) {
            if (line[index] != '`') {
                index += 1;
                continue;
            }
            const run = backtickRunLength(line, index);
            if (run == delimiter_len) return index;
            index += run;
        }
        return null;
    }

    /// An emoji shortcode's name, like `smile` or `+1`: no spaces or
    /// punctuation, so prose between two colons stays text.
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

    fn delimiterRunLength(line: []const u8, start: usize) usize {
        var end = start + 1;
        while (end < line.len and line[end] == line[start]) : (end += 1) {}
        return end - start;
    }

    /// Whether the `len` delimiter bytes at `start` can open a style: text
    /// follows them, and `_` does not sit inside a word, so `2 * 3 * 4`,
    /// `a == b` and `snake_case_name` stay text.
    fn canOpenStyle(line: []const u8, start: usize, len: usize) bool {
        const after = start + len;
        if (after >= line.len or std.ascii.isWhitespace(line[after])) return false;
        return line[start] != '_' or start == 0 or !std.ascii.isAlphanumeric(line[start - 1]);
    }

    /// Like `canOpenStyle`, mirrored: text precedes the delimiter, and `_`
    /// is not followed by a word.
    fn canCloseStyle(line: []const u8, start: usize, len: usize) bool {
        if (start == 0 or std.ascii.isWhitespace(line[start - 1])) return false;
        const after = start + len;
        return line[start] != '_' or after >= line.len or !std.ascii.isAlphanumeric(line[after]);
    }

    /// The first `delimiter` at or after `from` that can close a style.
    fn findClosingDelimiter(line: []const u8, from: usize, delimiter: []const u8) ?usize {
        var index = from;
        while (std.mem.findPos(u8, line, index, delimiter)) |found| {
            if (canCloseStyle(line, found, delimiter.len)) return found;
            index = found + 1;
        }
        return null;
    }

    fn makeDefaultSection(reader: *Reader) Node.Section {
        return .{ .default = reader.io_reader.buffer[reader.start..reader.io_reader.seek] };
    }

    const ParseLinkSectionError = error{ InvalidMarkdownFile, OutOfMemory } || std.Io.Reader.Error;

    fn parseLinkSection(
        arena: std.mem.Allocator,
        reader: *Reader,
        as: enum(u1) { image, link },
        options: Options,
    ) ParseLinkSectionError!Node.Section {
        const alt_text = try reader.takeBalanced('[', ']');
        if (try reader.io_reader.takeByte() != '(') return error.InvalidMarkdownFile;
        const contents = try reader.takeBalanced('(', ')');
        const content = switch (options.mode) {
            .loose => std.mem.trim(u8, contents, " \t"),
            .strict => strict: {
                if (!std.mem.eql(u8, contents, std.mem.trim(u8, contents, " \t"))) return error.InvalidMarkdownFile;
                break :strict contents;
            },
        };
        if (content.len == 0) return error.InvalidMarkdownFile;

        const separator = std.mem.indexOfAny(u8, content, " \t");
        const url = if (separator) |index| content[0..index] else content;
        if (url.len == 0) return error.InvalidMarkdownFile;
        const hover_text = if (separator) |index| hover: {
            const rest = std.mem.trim(u8, content[index..], " \t");
            if (rest.len == 0) break :hover &.{};
            if (rest.len < 2 or rest[0] != '"' or rest[rest.len - 1] != '"') return error.InvalidMarkdownFile;
            break :hover rest[1 .. rest.len - 1];
        } else &.{};

        const section: Node.Section = switch (as) {
            .image => .{
                .image = .{
                    .alt_text = try parseLineText(arena, alt_text, options),
                    .hover_text = hover_text,
                    .path = url,
                    .size = null,
                },
            },
            .link => .{
                .link = .{
                    .title = try parseLineText(arena, alt_text, options),
                    .hover_text = hover_text,
                    .url = url,
                },
            },
        };
        // Only commit the consumed bytes once nothing can fail anymore.
        reader.start = reader.io_reader.seek;
        return section;
    }

    const Reader = struct {
        start: usize,
        io_reader: std.Io.Reader,

        pub fn init(buffer: []const u8) Reader {
            return .{
                .start = 0,
                .io_reader = .fixed(buffer),
            };
        }

        pub fn isBlank(self: *Reader) !bool {
            return std.ascii.isWhitespace(try self.io_reader.peekByte());
        }

        pub fn skipBlank(self: *Reader) !void {
            while (try self.isBlank()) {
                self.io_reader.seek += 1;
            }
        }

        pub fn skip(self: *Reader, n: usize) void {
            self.start += n;
        }

        pub fn toss(self: *Reader, n: usize) void {
            std.debug.assert(self.io_reader.seek + n <= self.io_reader.end);
            self.io_reader.toss(n);
            self.start = self.io_reader.seek;
        }

        pub fn peekInclusive(self: *Reader, needle: []const u8) ![]u8 {
            const contents = self.io_reader.buffer[0..self.io_reader.end];
            const seek = self.io_reader.seek;

            if (std.mem.findPos(u8, contents, seek, needle)) |end| {
                @branchHint(.likely);
                return contents[seek .. end + needle.len];
            }

            return error.EndOfStream;
        }

        pub fn peekExclusive(self: *Reader, needle: []const u8) ![]u8 {
            const result = try self.peekInclusive(needle);
            return result[0 .. result.len - needle.len];
        }

        pub fn takeExclusive(self: *Reader, needle: []const u8) ![]u8 {
            const result = try self.peekExclusive(needle);
            self.io_reader.toss(result.len);
            return result;
        }

        /// The bytes up to the `close` that balances an already consumed
        /// `open`, consuming that `close`. Fails when it is missing.
        pub fn takeBalanced(self: *Reader, open: u8, close: u8) error{EndOfStream}![]u8 {
            const contents = self.io_reader.buffer[self.io_reader.seek..self.io_reader.end];
            var depth: usize = 0;
            for (contents, 0..) |byte, index| {
                if (byte == open) {
                    depth += 1;
                } else if (byte == close) {
                    if (depth == 0) {
                        self.io_reader.toss(index + 1);
                        return contents[0..index];
                    }
                    depth -= 1;
                }
            }
            return error.EndOfStream;
        }

        pub fn take(self: *Reader, end: usize) []u8 {
            const slice = self.io_reader.buffer[self.start..end];
            self.start = end;
            return slice;
        }
    };

    fn parseLineText(arena: std.mem.Allocator, line: []const u8, options: Options) ![]Node.Section {
        var arr: std.ArrayList(Node.Section) = try .initCapacity(arena, 2);
        errdefer arr.deinit(arena);

        var reader: Reader = .init(line);

        // Maybe empty line should error?
        loop: switch (reader.io_reader.takeByte() catch return &.{}) {
            '!' => {
                const section_start = reader.start;
                const next_byte = reader.io_reader.takeByte() catch {
                    try arr.append(arena, makeDefaultSection(&reader));
                    break :loop;
                };

                if (next_byte != '[') continue :loop next_byte;
                const seek_pos = reader.io_reader.seek;

                const section = parseLinkSection(arena, &reader, .image, options) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    reader.io_reader.seek = seek_pos;
                    const next_byte_inner = reader.io_reader.takeByte() catch {
                        try arr.append(arena, makeDefaultSection(&reader));
                        break :loop;
                    };
                    continue :loop next_byte_inner;
                };

                if (section_start != seek_pos - 2) {
                    try arr.append(arena, .{ .default = reader.io_reader.buffer[section_start .. seek_pos - 2] });
                }
                try arr.append(arena, section);
                continue :loop reader.io_reader.takeByte() catch break :loop;
            },
            '[' => {
                const section_start = reader.start;
                const seek_pos = reader.io_reader.seek;

                const section = parseLinkSection(arena, &reader, .link, options) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    reader.io_reader.seek = seek_pos;
                    const next_byte_inner = reader.io_reader.takeByte() catch {
                        try arr.append(arena, makeDefaultSection(&reader));
                        break :loop;
                    };
                    continue :loop next_byte_inner;
                };

                if (section_start != seek_pos - 1) {
                    try arr.append(arena, .{ .default = reader.io_reader.buffer[section_start .. seek_pos - 1] });
                }
                try arr.append(arena, section);
                continue :loop reader.io_reader.takeByte() catch break :loop;
            },
            '=', '~' => |c| {
                const opening_start = reader.io_reader.seek - 1;
                const delimiter_len = delimiterRunLength(line, opening_start);
                const content_start = opening_start + delimiter_len;
                const closing = if (delimiter_len == 2 and canOpenStyle(line, opening_start, 2))
                    findClosingDelimiter(line, content_start, line[opening_start..content_start])
                else
                    null;
                const end = closing orelse {
                    reader.io_reader.seek = content_start;
                    continue :loop reader.io_reader.takeByte() catch {
                        try arr.append(arena, makeDefaultSection(&reader));
                        break :loop;
                    };
                };

                if (reader.start != opening_start) {
                    try arr.append(arena, .{ .default = line[reader.start..opening_start] });
                }

                const nested = try parseLineText(arena, line[content_start..end], options);
                try arr.append(arena, if (c == '=') .{ .highlight = nested } else .{ .strike_through = nested });

                reader.io_reader.seek = end + 2;
                reader.start = reader.io_reader.seek;
                continue :loop reader.io_reader.takeByte() catch break :loop;
            },
            '`' => {
                const opening_start = reader.io_reader.seek - 1;
                const delimiter_len = backtickRunLength(line, opening_start);
                const content_start = opening_start + delimiter_len;
                const closing = findClosingBackticks(line, content_start, delimiter_len) orelse {
                    reader.io_reader.seek = content_start;
                    continue :loop reader.io_reader.takeByte() catch {
                        try arr.append(arena, makeDefaultSection(&reader));
                        break :loop;
                    };
                };

                if (reader.start != opening_start) {
                    try arr.append(arena, .{ .default = reader.io_reader.buffer[reader.start..opening_start] });
                }
                try arr.append(arena, .{ .code = line[content_start..closing] });
                reader.io_reader.seek = closing + delimiter_len;
                reader.start = reader.io_reader.seek;
                continue :loop reader.io_reader.takeByte() catch break :loop;
            },
            ':' => {
                const seek_pos = reader.io_reader.seek;
                const text: []const u8 = reader.takeExclusive(":") catch "";
                const buffer = reader.io_reader.buffer[0..reader.io_reader.end];
                // At word boundaries, so "10:30:00" stays text.
                const after = reader.io_reader.seek + 1;
                const bounded = (seek_pos < 2 or !std.ascii.isAlphanumeric(buffer[seek_pos - 2])) and
                    (after >= buffer.len or !std.ascii.isAlphanumeric(buffer[after]));
                if (!bounded or !isShortcodeName(text)) {
                    // Prose with two colons on a line ("Note: see https://..."):
                    // the first stays text and the scan resumes after it.
                    reader.io_reader.seek = seek_pos;
                    const next_byte_inner = reader.io_reader.takeByte() catch {
                        try arr.append(arena, makeDefaultSection(&reader));
                        break :loop;
                    };
                    continue :loop next_byte_inner;
                }

                if (reader.start != seek_pos - 1) {
                    try arr.append(arena, .{ .default = reader.take(seek_pos - 1) });
                }

                try arr.append(arena, .{ .emoji_shortcode = text });

                reader.toss(1);
                continue :loop reader.io_reader.takeByte() catch break :loop;
            },
            '*', '_' => |c| {
                const opening_start = reader.io_reader.seek - 1;
                const delimiter_len = @min(delimiterRunLength(line, opening_start), 3);
                const content_start = opening_start + delimiter_len;
                const closing = if (canOpenStyle(line, opening_start, delimiter_len))
                    findClosingDelimiter(line, content_start, line[opening_start..content_start])
                else
                    null;
                var end = closing orelse {
                    reader.io_reader.seek = content_start;
                    continue :loop reader.io_reader.takeByte() catch {
                        try arr.append(arena, makeDefaultSection(&reader));
                        break :loop;
                    };
                };
                // In a closing `***` the last two close this, the first an inner italic.
                if (delimiter_len == 2 and end + 2 < line.len and line[end + 2] == c) end += 1;

                if (reader.start != opening_start) {
                    try arr.append(arena, .{ .default = line[reader.start..opening_start] });
                }

                const nested = try parseLineText(arena, line[content_start..end], options);
                try arr.append(arena, switch (delimiter_len) {
                    1 => .{ .italic = nested },
                    2 => if (options.underline_extension and c == '_')
                        .{ .underline = nested }
                    else
                        .{ .bold = nested },
                    else => .{ .bold_italic = nested },
                });

                reader.io_reader.seek = end + delimiter_len;
                reader.start = reader.io_reader.seek;
                continue :loop reader.io_reader.takeByte() catch break :loop;
            },
            else => {
                continue :loop reader.io_reader.takeByte() catch {
                    try arr.append(arena, .{ .default = reader.io_reader.buffer[reader.start..] });
                    break :loop;
                };
            },
        }

        return arr.toOwnedSlice(arena);
    }
};
