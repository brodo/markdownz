//! Markdown read into nodes: its blocks by `Blocks.zig`, its inlines by `Inlines.zig`.

const std = @import("std");
const Blocks = @import("Blocks.zig");
const Inlines = @import("Inlines.zig");
const max_nesting_depth = 128;

/// What CommonMark reads characters by: the classes of characters a delimiter run of emphasis is
/// read by, the references to characters and backslash escapes it decodes, and the matching of
/// link labels.
pub const Characters = @import("Characters.zig");

pub const Autolink = Inlines.Autolink;
pub const autolinkEnd = Inlines.autolinkEnd;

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
        /// The first word of the info string.
        language: []const u8,
        /// What follows the opening fence, without the spaces around it, its backslash escapes
        /// and references to characters decoded; empty for an indented block.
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
    /// may run over lines. Its label is as written, with a line feed where a line ends; its
    /// destination and title are decoded, and `title` is empty where it has none.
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

    /// An inline, as CommonMark reads it. Emphasis nests: `***a***` is an italic that holds a
    /// bold. `sourcesOf` gives where each of the sections `parse` made is in the source.
    pub const Section = union(enum) {
        /// Text, its backslash escapes and references to characters decoded.
        default: []const u8,
        /// A code span's text: its line endings spaces, and the space at each end taken where
        /// both have one.
        code: []const u8,
        bold: []Section,
        italic: []Section,
        /// `__text__`, where `Options.underline_extension` asks for it.
        underline: []Section,
        /// GitHub's text struck through, between one tilde or two.
        strike_through: []Section,
        /// `==text==`, where `Options.highlight_extension` asks for it.
        highlight: []Section,
        subscript: []Section,
        superscript: []Section,
        /// `:name:`, where `Options.emoji_shortcodes` asks for it.
        emoji_shortcode: []const u8,
        /// Only present if `typographic_parsing` is enabled
        typographic: []const u8,
        /// Raw HTML, as written: a tag, a comment, a processing instruction, a declaration or a
        /// CDATA section.
        html: []const u8,
        /// The end of a line within a paragraph.
        soft_break,
        /// The end of a line after two spaces or more, or a backslash.
        hard_break,
        /// A link inline, by reference, an autolink `<…>`, or a bare address of GitHub's.
        link: struct {
            /// The link's text.
            title: []Section,
            /// Its title, decoded; empty where it has none.
            hover_text: []const u8,
            /// Its destination, decoded: `mailto:` before an email address.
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
    /// Parse `==text==` as a `highlight` node
    highlight_extension: bool = true,
    /// Parse `:name:` as an `emoji_shortcode` node
    emoji_shortcodes: bool = true,
    /// Take `{id}` at the end of an ATX heading as its `id`
    heading_ids: bool = true,
};

/// Parses `buffer` into a list of nodes, its blocks and inlines as CommonMark 0.31.2 reads them,
/// with the tables, tasks, text struck through and bare addresses of GitHub's extensions.
/// Malformed markdown is kept as text, so only allocation fails. Allocations are not freed
/// individually, so pass an arena. The result references `buffer`.
pub fn parse(arena: std.mem.Allocator, buffer: []const u8, options: Options) error{OutOfMemory}![]*Node {
    const from: usize = if (std.mem.startsWith(u8, buffer, "\xEF\xBB\xBF")) 3 else 0;
    var builder: Builder = .{
        .arena = arena,
        .buffer = buffer,
        .tree = try Blocks.parse(arena, buffer, from, max_nesting_depth),
        .options = options,
    };
    try builder.define(0);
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

/// The source of each of the sections `parse` made, of a node's text, a table's cell, or what a
/// section holds: a slice as long as `sections`. A section's source runs from its first byte to
/// its last, its markers and all; sections made otherwise have none.
pub fn sourcesOf(sections: []const Node.Section) []const Source {
    if (sections.len == 0) return &.{};
    const after: [*]const u8 = @ptrCast(sections.ptr + sections.len);
    const sources: [*]const Source = @ptrCast(@alignCast(after));
    return sources[0..sections.len];
}

fn Located(comptime T: type) type {
    return struct { value: T, source: Source };
}

/// What a text `parseInlines` reads is the content of, which says what of it is left out.
pub const Content = enum {
    /// A paragraph's or a heading's, its lines parted by line feeds: the spaces and tabs that
    /// start each line are left out, and the whitespace at the text's start and end.
    paragraph,
    /// A table's cell's, one line: the spaces and tabs around it are left out, and each `\|` in
    /// it is a pipe.
    cell,
};

/// A link reference definition, its destination and its title decoded.
pub const Definition = Inlines.Definition;

/// The link reference definitions inlines are read against, by their labels as
/// `Characters.normalizeLabel` makes them.
pub const Definitions = Inlines.Definitions;

/// Parses `text` alone into sections, as `parse` reads the inlines of a block whose content it is,
/// of the kind `content` says, with `options` and against the link reference `definitions`.
/// `sourcesOf` gives where each section is in `text`. Allocations are not freed individually, so
/// pass an arena.
pub fn parseInlines(
    arena: std.mem.Allocator,
    text: []const u8,
    content: Content,
    options: Options,
    definitions: *const Definitions,
) error{OutOfMemory}![]Node.Section {
    const read: Read = switch (content) {
        .paragraph => paragraph: {
            var joined: std.ArrayList(u8) = try .initCapacity(arena, text.len);
            var starts: std.ArrayList(usize) = .empty;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const trimmed = std.mem.trimStart(u8, line, " \t");
                if (starts.items.len > 0) joined.appendAssumeCapacity('\n');
                joined.appendSliceAssumeCapacity(trimmed);
                try starts.append(arena, @intFromPtr(trimmed.ptr) - @intFromPtr(text.ptr));
            }
            break :paragraph try paragraphText(arena, joined.items, starts.items, 0) orelse return &.{};
        },
        .cell => cell: {
            const trimmed = std.mem.trim(u8, text, " \t");
            break :cell try cellText(arena, trimmed, @intFromPtr(trimmed.ptr) - @intFromPtr(text.ptr));
        },
    };
    return Inlines.parse(arena, read.text, read.segments, .{ .definitions = definitions, .options = options });
}

/// A text to read the inlines of, and where its bytes are in the text read.
const Read = struct { text: []const u8, segments: []const Inlines.Segment };

/// What is left of a paragraph's `content` from `from` on, without the whitespace around it; null
/// where nothing is. `content` is its lines, without the spaces and tabs that start them, joined by
/// line feeds, and `starts` say where each of them is in the text read.
fn paragraphText(
    arena: std.mem.Allocator,
    content: []const u8,
    starts: []const usize,
    from: usize,
) error{OutOfMemory}!?Read {
    const body = std.mem.trim(u8, content[@min(from, content.len)..], " \t\n");
    if (body.len == 0) return null;
    const body_at = @intFromPtr(body.ptr) - @intFromPtr(content.ptr);
    var segments: std.ArrayList(Inlines.Segment) = .empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var content_at: usize = 0;
    for (starts) |source| {
        const line = lines.next().?;
        if (content_at + line.len >= body_at) {
            if (segments.items.len == 0) {
                try segments.append(arena, .{ .at = 0, .source = source + (body_at -| content_at) });
            } else try segments.append(arena, .{ .at = content_at - body_at, .source = source });
        }
        content_at += line.len + 1;
    }
    return .{ .text = body, .segments = segments.items };
}

/// A table's cell, each `\|` in it a pipe, whose text starts at `source` in the text read.
fn cellText(arena: std.mem.Allocator, text: []const u8, source: usize) error{OutOfMemory}!Read {
    if (std.mem.find(u8, text, "\\|") == null) {
        return .{ .text = text, .segments = try arena.dupe(Inlines.Segment, &.{.{ .at = 0, .source = source }}) };
    }
    var unpiped: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var segments: std.ArrayList(Inlines.Segment) = .empty;
    var pieces = std.mem.splitSequence(u8, text, "\\|");
    var at: usize = 0;
    var first = true;
    while (pieces.next()) |piece| : (first = false) {
        // Before each piece but the first, a pipe, where the pipe after its backslash was.
        const pipe = @intFromBool(!first);
        try segments.append(arena, .{ .at = unpiped.items.len, .source = source + at - pipe });
        if (!first) unpiped.appendAssumeCapacity('|');
        unpiped.appendSliceAssumeCapacity(piece);
        at += piece.len + 2;
    }
    return .{ .text = unpiped.items, .segments = segments.items };
}

/// Makes nodes of the blocks `Blocks.parse` read.
const Builder = struct {
    arena: std.mem.Allocator,
    buffer: []const u8,
    tree: Blocks.Tree,
    options: Options,
    definitions: Inlines.Definitions = .empty,

    /// Takes the link reference definitions of the paragraphs in the container `id`, and in the
    /// containers it holds, in the order of the text.
    fn define(b: *Builder, id: u32) error{OutOfMemory}!void {
        for (b.tree.node(id).children.items) |child| {
            const block = b.tree.node(child);
            switch (block.kind) {
                .document, .quote, .list, .item => try b.define(child),
                .paragraph, .heading => if (block.kind == .paragraph or block.setext) {
                    if (b.taskSkip(id, child) > 0) continue;
                    const text = try Blocks.content(b.arena, block.lines.items);
                    var at: usize = 0;
                    while (at < text.len) {
                        const definition = Blocks.parseDefinition(text[at..]) orelse break;
                        at += definition.end + 1;
                        const label = try Characters.normalizeLabel(b.arena, definition.label);
                        const entry = try b.definitions.getOrPut(b.arena, label);
                        if (entry.found_existing) continue;
                        entry.value_ptr.* = .{
                            .url = try Characters.unescape(b.arena, definition.url),
                            .title = try Characters.unescape(b.arena, definition.title),
                        };
                    }
                },
                else => {},
            }
        }
    }

    /// How many bytes of the block `id` a task's marker takes, where it is the first paragraph
    /// of the item `parent`.
    fn taskSkip(b: *Builder, parent: u32, id: u32) usize {
        const item = b.tree.node(parent);
        const block = b.tree.node(id);
        if (item.kind != .item or item.children.items[0] != id or block.kind != .paragraph) return 0;
        const marker = taskMarker(std.mem.trimStart(u8, block.lines.items[0].text, " \t")) orelse return 0;
        return marker.len;
    }

    /// Where the first byte of `bytes`, a slice of the text of `line`, is in the buffer.
    fn offsetOf(b: *Builder, bytes: []const u8, line: Blocks.Line) usize {
        if (bytes.len == 0) return b.tree.line_ends[line.index];
        const at = @intFromPtr(bytes.ptr);
        const start = @intFromPtr(b.buffer.ptr);
        if (at >= start and at <= start + b.buffer.len) return at - start;
        // A line whose tab was taken in part is a copy, whose end is the line's end.
        const in_line = at - @intFromPtr(line.text.ptr);
        return b.tree.line_ends[line.index] - (line.text.len - in_line);
    }

    /// The sections of `text`, a slice of the text of `line`.
    fn lineInlines(b: *Builder, text: []const u8, line: Blocks.Line) error{OutOfMemory}![]Node.Section {
        return b.inlines(.{ .text = text, .segments = &.{.{ .at = 0, .source = b.offsetOf(text, line) }} });
    }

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
                const has_id = b.options.heading_ids and brace != null and line.len > 1 and line[line.len - 1] == '}';
                const text = if (has_id) std.mem.trimEnd(u8, line[0..brace.?], " \t") else line;
                break :heading try b.create(.{ .heading = .{
                    .id = if (has_id) line[brace.? + 1 .. line.len - 1] else null,
                    .level = block.level,
                    .text = try b.lineInlines(text, block.lines.items[0]),
                    .parent = null,
                    .children = .empty,
                } }, block.start, end);
            },
            .rule => try b.create(.horizontal_rule, block.start, end),
            .fenced_code, .indented_code => code: {
                const fenced = block.kind == .fenced_code;
                const info = try Characters.unescape(b.arena, block.info);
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

    /// The sections of a text, whose bytes its segments say where in the buffer they are.
    fn inlines(b: *Builder, read: Read) error{OutOfMemory}![]Node.Section {
        const context: Inlines.Context = .{ .definitions = &b.definitions, .options = b.options };
        return Inlines.parse(b.arena, read.text, read.segments, context);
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
                .url = try Characters.unescape(b.arena, definition.url),
                .title = try Characters.unescape(b.arena, definition.title),
            } }, start, b.tree.line_ends[held[line + count - 1].index]));
            line += count;
            at += definition.end + 1;
        };
        if (line == held.len) return;
        const starts = try b.arena.alloc(usize, held.len);
        for (held, starts) |held_line, *source| {
            source.* = b.offsetOf(std.mem.trimStart(u8, held_line.text, " \t"), held_line);
        }
        const body = try paragraphText(b.arena, text, starts, at) orelse return;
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
            .header = try b.cell(text, held[0]),
            .values = try b.arena.alloc([]Node.Section, rows.len),
        };
        for (rows, 0..) |row, r| {
            const cells = try Blocks.cells(b.arena, row.text);
            for (columns, 0..) |*column, c| {
                column.values[r] = if (c < cells.len) try b.cell(cells[c], row) else &.{};
            }
        }
        return columns;
    }

    /// A table's cell, a slice of the text of `row`, each `\|` in it a pipe.
    fn cell(b: *Builder, text: []const u8, row: Blocks.Line) error{OutOfMemory}![]Node.Section {
        return b.inlines(try cellText(b.arena, text, b.offsetOf(text, row)));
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
        .default, .typographic, .html => |text| try writeEscaped(w, text),
        .code => |text| {
            try w.writeByte('`');
            try writeEscaped(w, text);
            try w.writeByte('`');
        },
        .soft_break, .hard_break => try w.writeAll("\\n"),
        .emoji_shortcode => |name| try w.print(":{s}:", .{name}),
        .bold, .italic, .underline, .strike_through, .highlight, .subscript, .superscript => |nested| {
            try writePlain(w, nested);
        },
        .link => |link| try writePlain(w, link.title),
        .image => |image| try writePlain(w, image.alt_text),
    };
}

/// A section's text in runs, as `writeRuns` writes them: what styles it and its text.
const Run = struct {
    link: ?Target = null,
    image: ?Target = null,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    highlight: bool = false,
    code: bool = false,
    html: bool = false,
    emoji: bool = false,
    text: []const u8 = "",

    const Target = struct { url: []const u8, title: []const u8 };

    fn sameTarget(a: ?Target, b: ?Target) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return std.mem.eql(u8, x.url, y.url) and std.mem.eql(u8, x.title, y.title);
    }

    fn sameStyle(a: Run, b: Run) bool {
        return sameTarget(a.link, b.link) and sameTarget(a.image, b.image) and a.bold == b.bold and
            a.italic == b.italic and a.underline == b.underline and a.strike == b.strike and
            a.highlight == b.highlight and a.code == b.code and a.html == b.html and a.emoji == b.emoji;
    }
};

fn collectRuns(arena: std.mem.Allocator, out: *std.ArrayList(Run), sections: []const Node.Section, style: Run) !void {
    for (sections) |section| {
        var run = style;
        switch (section) {
            .default, .typographic => |text| run.text = text,
            .code => |text| {
                run.code = true;
                run.text = text;
            },
            .html => |text| {
                run.html = true;
                run.text = text;
            },
            .emoji_shortcode => |name| {
                run.emoji = true;
                run.text = name;
            },
            .soft_break => run.text = " ",
            .hard_break => run.text = "\n",
            .bold, .italic, .underline, .strike_through, .highlight, .subscript, .superscript => |nested| {
                switch (section) {
                    .bold => run.bold = true,
                    .italic => run.italic = true,
                    .underline => run.underline = true,
                    .strike_through => run.strike = true,
                    .highlight => run.highlight = true,
                    else => {},
                }
                try collectRuns(arena, out, nested, run);
                continue;
            },
            .link => |link| {
                run.link = .{ .url = link.url, .title = link.hover_text };
                try collectRuns(arena, out, link.title, run);
                continue;
            },
            .image => |image| {
                run.image = .{ .url = image.path, .title = image.hover_text };
                try collectRuns(arena, out, image.alt_text, run);
                continue;
            },
        }
        if (run.text.len == 0) continue;
        if (out.items.len > 0 and out.items[out.items.len - 1].sameStyle(run)) {
            const last = &out.items[out.items.len - 1];
            last.text = try std.mem.concat(arena, u8, &.{ last.text, run.text });
        } else try out.append(arena, run);
    }
}

fn writeTarget(w: *std.Io.Writer, tag: []const u8, target: Run.Target) !void {
    try w.print("<{s} {s}", .{ tag, target.url });
    if (target.title.len > 0) try w.print(" \"{s}\"", .{target.title});
    try w.writeByte('>');
}

/// `sections` as runs of text, each in tags for its styles: `<a url "title">` for a link, `<img
/// path "title">` for an image, `<b>`, `<i>`, `<u>`, `<s>`, `<m>` for highlight, `<c>` for code,
/// `<h>` for HTML and `<e>` for an emoji's name. A soft break is a space and a hard one a line
/// feed.
fn writeRuns(arena: std.mem.Allocator, w: *std.Io.Writer, sections: []const Node.Section) !void {
    var runs: std.ArrayList(Run) = .empty;
    try collectRuns(arena, &runs, sections, .{});
    for (runs.items) |run| {
        if (run.link) |link| try writeTarget(w, "a", link);
        if (run.image) |image| try writeTarget(w, "img", image);
        const tags = [_]struct { bool, []const u8 }{
            .{ run.bold, "b" },      .{ run.italic, "i" }, .{ run.underline, "u" }, .{ run.strike, "s" },
            .{ run.highlight, "m" }, .{ run.code, "c" },   .{ run.html, "h" },      .{ run.emoji, "e" },
        };
        for (tags) |tag| if (tag[0]) try w.print("<{s}>", .{tag[1]});
        try w.writeAll(run.text);
        var i = tags.len;
        while (i > 0) {
            i -= 1;
            if (tags[i][0]) try w.print("</{s}>", .{tags[i][1]});
        }
        if (run.image != null) try w.writeAll("</img>");
        if (run.link != null) try w.writeAll("</a>");
    }
}

fn writeLines(w: *std.Io.Writer, lines: []const []const u8) !void {
    if (lines.len > 0) try w.writeAll(": ");
    for (lines, 0..) |line, i| {
        if (i > 0) try w.writeAll("\\n");
        try w.writeAll(line);
    }
}

/// A text in runs, as `writeRuns` writes it, where `runs` is given, or else plain.
fn writeText(w: *std.Io.Writer, runs: ?std.mem.Allocator, sections: []const Node.Section) !void {
    if (runs) |arena| return writeRuns(arena, w, sections);
    return writePlain(w, sections);
}

fn writeBlocks(w: *std.Io.Writer, nodes: []const *Node, depth: usize, runs: ?std.mem.Allocator) !void {
    for (nodes) |node| {
        try w.splatByteAll(' ', depth * 2);
        switch (node.*) {
            .text => |sections| {
                try w.writeAll("p: ");
                try writeText(w, runs, sections);
            },
            .heading => |heading| {
                try w.print("h{d}", .{heading.level});
                if (heading.text.len > 0) try w.writeAll(": ");
                try writeText(w, runs, heading.text);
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
                try writeBlocks(w, quote.items, depth + 1, runs);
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
                    try writeBlocks(w, element.children.items, depth + 2, runs);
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
                        try writeText(w, runs, if (row == 0) column.header else column.values[row - 1]);
                        try w.writeAll(" |");
                    }
                    try w.writeByte('\n');
                }
                continue;
            },
            .footnote, .alert, .container => try w.writeAll(@tagName(node.*)),
        }
        try w.writeByte('\n');
        if (node.* == .heading) try writeBlocks(w, node.heading.children.items, depth, runs);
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
        try writeBlocks(&out.writer, nodes, 0, null);
        const want = try std.mem.concat(arena.allocator(), u8, &.{ out.written()[0..head], expected });
        try std.testing.expectEqualStrings(want, out.written());
    }
}

/// Like `expectBlocks`, with the texts in runs, as `writeRuns` writes them, and the options of
/// CommonMark with GitHub's extensions alone.
fn expectRuns(cases: []const Case) !void {
    return expectRunsWith(.{ .highlight_extension = false, .emoji_shortcodes = false, .heading_ids = false }, cases);
}

fn expectRunsWith(options: Options, cases: []const Case) !void {
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const text, const expected = case;
        const nodes = try parse(arena.allocator(), text, options);
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try out.writer.print("read: {s}\n", .{text});
        const head = out.written().len;
        try writeBlocks(&out.writer, nodes, 0, arena.allocator());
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
    try expectRuns(&.{
        .{ "[foo]: /url \"title\"\n\n[foo]", "def [foo]: /url \"title\"\np: <a /url \"title\">foo</a>\n" },
        .{
            "   [foo]: \n      /url  \n           'the title'  \n\n[foo]",
            "def [foo]: /url \"the title\"\np: <a /url \"the title\">foo</a>\n",
        },
        .{
            "[Foo bar]:\n<my url>\n'title'\n\n[Foo bar]",
            "def [Foo bar]: my url \"title\"\np: <a my url \"title\">Foo bar</a>\n",
        },
        .{
            "[foo]: /url '\ntitle\nline1\nline2\n'\n\n[foo]",
            "def [foo]: /url \"\\ntitle\\nline1\\nline2\\n\"\np: <a /url \"\ntitle\nline1\nline2\n\">foo</a>\n",
        },
        .{
            "[foo]: /url 'title\n\nwith blank line'\n\n[foo]",
            "p: [foo]: /url 'title\np: with blank line'\np: [foo]\n",
        },
        .{ "[foo]:\n/url\n\n[foo]", "def [foo]: /url\np: <a /url>foo</a>\n" },
        .{ "[foo]:\n\n[foo]", "p: [foo]:\np: [foo]\n" },
        .{ "[foo]: <>\n\n[foo]", "def [foo]: \np: <a >foo</a>\n" },
        .{ "[foo]: <bar>(baz)\n\n[foo]", "p: [foo]: <h><bar></h>(baz)\np: [foo]\n" },
        .{
            "[foo]: /url\\bar\\*baz \"foo\\\"bar\\baz\"\n\n[foo]",
            "def [foo]: /url\\bar*baz \"foo\"bar\\baz\"\np: <a /url\\bar*baz \"foo\"bar\\baz\">foo</a>\n",
        },
        .{ "[foo]: /url \"title\" ok", "p: [foo]: /url \"title\" ok\n" },
        .{ "[foo]: /url\n\"title\" ok", "def [foo]: /url\np: \"title\" ok\n" },
        .{ "    [foo]: /url \"title\"\n\n[foo]", "code: [foo]: /url \"title\"\np: [foo]\n" },
        .{ "```\n[foo]: /url\n```\n\n[foo]", "code: [foo]: /url\np: [foo]\n" },
        .{ "Foo\n[bar]: /baz\n\n[bar]", "p: Foo [bar]: /baz\np: [bar]\n" },
        .{ "# [Foo]\n[foo]: /url\n> bar", "h1: <a /url>Foo</a>\ndef [foo]: /url\nquote\n  p: bar\n" },
        .{ "[foo]: /url\nbar\n===\n[foo]", "def [foo]: /url\nh1: bar\np: <a /url>foo</a>\n" },
        .{ "[foo]: /url\n===\n[foo]", "def [foo]: /url\np: === <a /url>foo</a>\n" },
        .{
            "[foo]: /foo-url \"foo\"\n[bar]: /bar-url\n  \"bar\"\n[baz]: /baz-url\n\n[foo],\n[bar],\n[baz]",
            "def [foo]: /foo-url \"foo\"\ndef [bar]: /bar-url \"bar\"\ndef [baz]: /baz-url\n" ++
                "p: <a /foo-url \"foo\">foo</a>, <a /bar-url \"bar\">bar</a>, <a /baz-url>baz</a>\n",
        },
        .{ "[foo]\n\n> [foo]: /url", "p: <a /url>foo</a>\nquote\n  def [foo]: /url\n" },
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
        .{ "aaa     \nbbb     ", "p: aaa\\nbbb\n" },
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
        .{ "a\\\\|b | c\n--- | ---", "table -,-\n  | a|b | c |\n" },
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

    for ([_][]const u8{ "*abc", "x _y", ":abc", "::", "**x*y" }) |source| {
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

test "a paragraph's lines are parted by soft and hard breaks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nodes = try parse(arena.allocator(), "one\n  two  \nthree  \n\nfour\r\nfive\r\n", .{});
    try std.testing.expectEqual(@as(usize, 2), nodes.len);
    const first = nodes[0].text;
    try std.testing.expectEqual(@as(usize, 5), first.len);
    try std.testing.expectEqualStrings("one", first[0].default);
    try std.testing.expect(first[1] == .soft_break);
    try std.testing.expectEqualStrings("two", first[2].default);
    try std.testing.expect(first[3] == .hard_break);
    try std.testing.expectEqualStrings("three", first[4].default);
    try std.testing.expect(nodes[1].text[1] == .soft_break);

    // Inlines run over the lines of a paragraph.
    const styled = try parse(arena.allocator(), "a **b\nc** d", .{});
    try std.testing.expect(styled[0].text[1].bold[1] == .soft_break);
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
    // `***both***` is an italic that holds a bold.
    try std.testing.expectEqual(@as(usize, 4), countSectionTag(sections, .italic));
    try std.testing.expectEqual(@as(usize, 2), countSectionTag(sections, .bold));
    try std.testing.expect(sections[8].italic[0] == .bold);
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

// The inlines, on the examples of CommonMark 0.31.2's specification and GitHub's, the tests of
// GitDesk's Markdown reader, which these come from.

test "backslash escapes" {
    try expectRuns(&.{
        .{
            "\\!\\\"\\#\\$\\%\\&\\'\\(\\)\\*\\+\\,\\-\\.\\/\\:\\;\\<\\=\\>\\?\\@\\[\\\\\\]\\^\\_\\`\\{\\|\\}\\~",
            "p: !\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~\n",
        },
        .{ "\\\t\\A\\a\\ \\3\\φ\\«", "p: \\\t\\A\\a\\ \\3\\φ\\«\n" },
        .{
            "\\*not emphasized*\n\\<br/> not a tag\n\\[not a link](/foo)\n\\`not code`\n1\\. not a list\n" ++
                "\\* not a list\n\\# not a heading\n\\[foo]: /url \"not a reference\"\n\\&ouml; not a character entity",
            "p: *not emphasized* <br/> not a tag [not a link](/foo) `not code` 1. not a list * not a list " ++
                "# not a heading [foo]: /url \"not a reference\" &ouml; not a character entity\n",
        },
        .{ "\\\\*emphasis*", "p: \\<i>emphasis</i>\n" },
        .{ "foo\\\nbar", "p: foo\nbar\n" },
        .{ "`` \\[\\` ``", "p: <c>\\[\\`</c>\n" },
        .{ "    \\[\\]", "code: \\[\\]\n" },
        .{ "~~~\n\\[\\]\n~~~", "code: \\[\\]\n" },
        .{ "<https://example.com?find=\\*>", "p: <a https://example.com?find=\\*>https://example.com?find=\\*</a>\n" },
        .{ "<a href=\"/bar\\/)\">", "html: <a href=\"/bar\\/)\">\n" },
        .{ "[foo](/bar\\* \"ti\\*tle\")", "p: <a /bar* \"ti*tle\">foo</a>\n" },
        .{ "[foo]\n\n[foo]: /bar\\* \"ti\\*tle\"", "p: <a /bar* \"ti*tle\">foo</a>\ndef [foo]: /bar* \"ti*tle\"\n" },
        .{ "``` foo\\+bar\nfoo\n```", "code(foo+bar): foo\n" },
    });
}

test "entity and numeric character references" {
    try expectRuns(&.{
        .{ "&nbsp; &amp; &copy; &AElig; &Dcaron;", "p: \u{A0} & © Æ Ď\n" },
        .{ "&frac34; &HilbertSpace; &DifferentialD; &ClockwiseContourIntegral; &ngE;", "p: ¾ ℋ ⅆ ∲ ≧̸\n" },
        .{ "&#35; &#1234; &#992; &#0;", "p: # Ӓ Ϡ \u{FFFD}\n" },
        .{ "&#X22; &#XD06; &#xcab;", "p: \" ആ ಫ\n" },
        .{ "&nbsp &x; &#; &#x;\n&#87654321;\n&#abcdef0;\n&ThisIsNotDefined; &hi?;", "p: &nbsp &x; &#; &#x; " ++
            "&#87654321; &#abcdef0; &ThisIsNotDefined; &hi?;\n" },
        .{ "&copy", "p: &copy\n" },
        .{ "&MadeUpEntity;", "p: &MadeUpEntity;\n" },
        .{ "[foo](/f&ouml;&ouml; \"f&ouml;&ouml;\")", "p: <a /föö \"föö\">foo</a>\n" },
        .{ "``` f&ouml;&ouml;\nfoo\n```", "code(föö): foo\n" },
        .{ "`f&ouml;&ouml;`", "p: <c>f&ouml;&ouml;</c>\n" },
        .{ "    f&ouml;f&ouml;", "code: f&ouml;f&ouml;\n" },
        .{ "&#42;foo&#42;\n*foo*", "p: *foo* <i>foo</i>\n" },
        .{ "&#42; foo\n\n* foo", "p: * foo\nlist * tight\n  item\n    p: foo\n" },
        .{ "foo&#10;&#10;bar", "p: foo\n\nbar\n" },
        .{ "&#9;foo", "p: \tfoo\n" },
        .{ "[a](url &quot;tit&quot;)", "p: [a](url \"tit\")\n" },
        .{ "[link](/f&amp;g)", "p: <a /f&g>link</a>\n" },
    });
}

test "code spans" {
    try expectRuns(&.{
        .{ "`foo`", "p: <c>foo</c>\n" },
        .{ "`` foo ` bar ``", "p: <c>foo ` bar</c>\n" },
        .{ "` `` `", "p: <c>``</c>\n" },
        .{ "`  ``  `", "p: <c> `` </c>\n" },
        .{ "` a`", "p: <c> a</c>\n" },
        .{ "` `\n`  `", "p: <c> </c> <c>  </c>\n" },
        .{ "``\nfoo\nbar  \nbaz\n``", "p: <c>foo bar   baz</c>\n" },
        .{ "``\nfoo \n``", "p: <c>foo </c>\n" },
        .{ "`foo   bar \nbaz`", "p: <c>foo   bar  baz</c>\n" },
        .{ "`foo\\`bar`", "p: <c>foo\\</c>bar`\n" },
        .{ "``foo`bar``", "p: <c>foo`bar</c>\n" },
        .{ "` foo `` bar `", "p: <c>foo `` bar</c>\n" },
        .{ "*foo`*`", "p: *foo<c>*</c>\n" },
        .{ "[not a `link](/foo`)", "p: [not a <c>link](/foo</c>)\n" },
        .{ "`<a href=\"`\">`", "p: <c><a href=\"</c>\">`\n" },
        .{ "<a href=\"`\">`", "p: <h><a href=\"`\"></h>`\n" },
        .{ "`<https://foo.bar.`baz>`", "p: <c><https://foo.bar.</c>baz>`\n" },
        .{ "<https://foo.bar.`baz>`", "p: <a https://foo.bar.`baz>https://foo.bar.`baz</a>`\n" },
        .{ "```foo``", "p: ```foo``\n" },
        .{ "`foo", "p: `foo\n" },
        .{ "`foo``bar``", "p: `foo<c>bar</c>\n" },
    });
}

test "emphasis and strong emphasis" {
    try expectRuns(&.{
        .{ "*foo bar*", "p: <i>foo bar</i>\n" },
        .{ "a * foo bar*", "p: a * foo bar*\n" },
        .{ "a*\"foo\"*", "p: a*\"foo\"*\n" },
        .{ "a * b *", "p: a * b *\n" },
        .{ "foo*bar*", "p: foo<i>bar</i>\n" },
        .{ "5*6*78", "p: 5<i>6</i>78\n" },
        .{ "_foo bar_", "p: <i>foo bar</i>\n" },
        .{ "_ foo bar_", "p: _ foo bar_\n" },
        .{ "a_\"foo\"_", "p: a_\"foo\"_\n" },
        .{ "foo_bar_", "p: foo_bar_\n" },
        .{ "5_6_78", "p: 5_6_78\n" },
        .{ "пристаням_стремятся_", "p: пристаням_стремятся_\n" },
        .{ "aa_\"bb\"_cc", "p: aa_\"bb\"_cc\n" },
        .{ "foo-_(bar)_", "p: foo-<i>(bar)</i>\n" },
        .{ "_foo*", "p: _foo*\n" },
        .{ "*foo bar *", "p: *foo bar *\n" },
        .{ "*foo bar\n*", "p: *foo bar *\n" },
        .{ "*(*foo)", "p: *(*foo)\n" },
        .{ "*(*foo*)*", "p: <i>(foo)</i>\n" },
        .{ "*foo*bar", "p: <i>foo</i>bar\n" },
        .{ "_foo bar _", "p: _foo bar _\n" },
        .{ "_(_foo)", "p: _(_foo)\n" },
        .{ "_(_foo_)_", "p: <i>(foo)</i>\n" },
        .{ "_foo_bar", "p: _foo_bar\n" },
        .{ "_пристаням_стремятся", "p: _пристаням_стремятся\n" },
        .{ "_foo_bar_baz_", "p: <i>foo_bar_baz</i>\n" },
        .{ "_(bar)_.", "p: <i>(bar)</i>.\n" },
        .{ "**foo bar**", "p: <b>foo bar</b>\n" },
        .{ "** foo bar**", "p: ** foo bar**\n" },
        .{ "a**\"foo\"**", "p: a**\"foo\"**\n" },
        .{ "foo**bar**", "p: foo<b>bar</b>\n" },
        .{ "__foo bar__", "p: <b>foo bar</b>\n" },
        .{ "__ foo bar__", "p: __ foo bar__\n" },
        .{ "__\nfoo bar__", "p: __ foo bar__\n" },
        .{ "a__\"foo\"__", "p: a__\"foo\"__\n" },
        .{ "foo__bar__", "p: foo__bar__\n" },
        .{ "5__6__78", "p: 5__6__78\n" },
        .{ "__foo, __bar__, baz__", "p: <b>foo, bar, baz</b>\n" },
        .{ "foo-__(bar)__", "p: foo-<b>(bar)</b>\n" },
        .{ "**foo bar **", "p: **foo bar **\n" },
        .{ "**(**foo)", "p: **(**foo)\n" },
        .{ "*(**foo**)*", "p: <i>(</i><b><i>foo</i></b><i>)</i>\n" },
        .{ "**foo \"*bar*\" foo**", "p: <b>foo \"</b><b><i>bar</i></b><b>\" foo</b>\n" },
        .{ "**foo**bar", "p: <b>foo</b>bar\n" },
        .{ "__foo bar __", "p: __foo bar __\n" },
        .{ "__(__foo)", "p: __(__foo)\n" },
        .{ "_(__foo__)_", "p: <i>(</i><b><i>foo</i></b><i>)</i>\n" },
        .{ "__foo__bar", "p: __foo__bar\n" },
        .{ "__foo__bar__baz__", "p: <b>foo__bar__baz</b>\n" },
        .{ "__(bar)__.", "p: <b>(bar)</b>.\n" },
        .{ "*foo [bar](/url)*", "p: <i>foo </i><a /url><i>bar</i></a>\n" },
        .{ "*foo\nbar*", "p: <i>foo bar</i>\n" },
        .{ "_foo __bar__ baz_", "p: <i>foo </i><b><i>bar</i></b><i> baz</i>\n" },
        .{ "*foo *bar**", "p: <i>foo bar</i>\n" },
        .{ "*foo**bar**baz*", "p: <i>foo</i><b><i>bar</i></b><i>baz</i>\n" },
        .{ "*foo**bar*", "p: <i>foo**bar</i>\n" },
        .{ "***foo** bar*", "p: <b><i>foo</i></b><i> bar</i>\n" },
        .{ "*foo **bar***", "p: <i>foo </i><b><i>bar</i></b>\n" },
        .{ "foo***bar***baz", "p: foo<b><i>bar</i></b>baz\n" },
        .{ "foo******bar*********baz", "p: foo<b>bar</b>***baz\n" },
        .{ "*foo **bar *baz* bim** bop*", "p: <i>foo </i><b><i>bar baz bim</i></b><i> bop</i>\n" },
        .{ "** is not an empty emphasis", "p: ** is not an empty emphasis\n" },
        .{ "**** is not an empty strong emphasis", "p: **** is not an empty strong emphasis\n" },
        .{ "__foo _bar_ baz__", "p: <b>foo </b><b><i>bar</i></b><b> baz</b>\n" },
        .{ "foo *\\**", "p: foo <i>*</i>\n" },
        .{ "foo **\\***", "p: foo <b>*</b>\n" },
        .{ "foo *_*", "p: foo <i>_</i>\n" },
        .{ "**foo*", "p: *<i>foo</i>\n" },
        .{ "*foo**", "p: <i>foo</i>*\n" },
        .{ "***foo**", "p: *<b>foo</b>\n" },
        .{ "****foo*", "p: ***<i>foo</i>\n" },
        .{ "**foo***", "p: <b>foo</b>*\n" },
        .{ "*foo****", "p: <i>foo</i>***\n" },
        .{ "*[bar*](/url)", "p: *<a /url>bar*</a>\n" },
        .{ "_foo [bar_](/url)", "p: _foo <a /url>bar_</a>\n" },
        .{ "*<img src=\"foo\" title=\"*\"/>", "p: *<h><img src=\"foo\" title=\"*\"/></h>\n" },
        .{ "**<a href=\"**\">", "p: **<h><a href=\"**\"></h>\n" },
        .{ "*a `*`*", "p: <i>a </i><i><c>*</c></i>\n" },
        .{ "_a `_`_", "p: <i>a </i><i><c>_</c></i>\n" },
        .{ "**a<https://foo.bar/?q=**>", "p: **a<a https://foo.bar/?q=**>https://foo.bar/?q=**</a>\n" },
    });
}

test "emphasis nests as CommonMark nests it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const nodes = try parse(arena.allocator(), "***a*** *b **c***", .{});
    const sections = nodes[0].text;
    try std.testing.expectEqualStrings("a", sections[0].italic[0].bold[0].default);
    try std.testing.expectEqualStrings("b ", sections[2].italic[0].default);
    try std.testing.expectEqualStrings("c", sections[2].italic[1].bold[0].default);
}

test "strikethrough" {
    try expectRuns(&.{
        .{ "~~Hi~~ Hello, ~there~ world!", "p: <s>Hi</s> Hello, <s>there</s> world!\n" },
        .{ "This ~~has a\n\nnew paragraph~~.", "p: This ~~has a\np: new paragraph~~.\n" },
        .{ "This will ~~~not~~~ strike.", "p: This will ~~~not~~~ strike.\n" },
        .{ "**~~both~~**", "p: <b><s>both</s></b>\n" },
        .{ "a ~ b", "p: a ~ b\n" },
        .{ "~~a~ b~", "p: ~~a~ b~\n" },
    });
}

test "links" {
    try expectRuns(&.{
        .{ "[link](/uri \"title\")", "p: <a /uri \"title\">link</a>\n" },
        .{ "[link](/uri)", "p: <a /uri>link</a>\n" },
        .{ "[](./target.md)", "p: \n" },
        .{ "[link]()", "p: <a >link</a>\n" },
        .{ "[link](<>)", "p: <a >link</a>\n" },
        .{ "[]()", "p: \n" },
        .{ "[link](/my uri)", "p: [link](/my uri)\n" },
        .{ "[link](</my uri>)", "p: <a /my uri>link</a>\n" },
        .{ "[link](foo\nbar)", "p: [link](foo bar)\n" },
        .{ "[link](<foo\nbar>)", "p: [link](<h><foo\nbar></h>)\n" },
        .{ "[a](<b)c>)", "p: <a b)c>a</a>\n" },
        .{ "[link](<foo\\>)", "p: [link](<foo>)\n" },
        .{ "[a](<b)c\n[a](<b)c>\n[a](<b>c)", "p: [a](<b)c [a](<b)c> [a](<h><b></h>c)\n" },
        .{ "[link](\\(foo\\))", "p: <a (foo)>link</a>\n" },
        .{ "[link](foo(and(bar)))", "p: <a foo(and(bar))>link</a>\n" },
        .{ "[link](foo(and(bar))", "p: [link](foo(and(bar))\n" },
        .{ "[link](foo\\(and\\(bar\\))", "p: <a foo(and(bar)>link</a>\n" },
        .{ "[link](<foo(and(bar)>)", "p: <a foo(and(bar)>link</a>\n" },
        .{ "[link](foo\\)\\:)", "p: <a foo):>link</a>\n" },
        .{
            "[link](#fragment)\n\n[link](https://example.com#fragment)",
            "p: <a #fragment>link</a>\np: <a https://example.com#fragment>link</a>\n",
        },
        .{ "[link](foo\\bar)", "p: <a foo\\bar>link</a>\n" },
        .{ "[link](foo%20b&auml;)", "p: <a foo%20bä>link</a>\n" },
        .{ "[link](\"title\")", "p: <a \"title\">link</a>\n" },
        .{
            "[link](/url \"title\")\n[link](/url 'title')\n[link](/url (title))",
            "p: <a /url \"title\">link</a> <a /url \"title\">link</a> <a /url \"title\">link</a>\n",
        },
        .{ "[link](/url \"title \\\"&quot;\")", "p: <a /url \"title \"\"\">link</a>\n" },
        .{ "[link](/url\u{A0}\"title\")", "p: <a /url\u{A0}\"title\">link</a>\n" },
        .{ "[link](/url \"title \"and\" title\")", "p: [link](/url \"title \"and\" title\")\n" },
        .{ "[link](/url 'title \"and\" title')", "p: <a /url \"title \"and\" title\">link</a>\n" },
        .{ "[link](   /uri\n  \"title\"  )", "p: <a /uri \"title\">link</a>\n" },
        .{ "[link] (/uri)", "p: [link] (/uri)\n" },
        .{ "[link [foo [bar]]](/uri)", "p: <a /uri>link [foo [bar]]</a>\n" },
        .{ "[link] bar](/uri)", "p: [link] bar](/uri)\n" },
        .{ "[link [bar](/uri)", "p: [link <a /uri>bar</a>\n" },
        .{ "[link \\[bar](/uri)", "p: <a /uri>link [bar</a>\n" },
        .{
            "[link *foo **bar** `#`*](/uri)",
            "p: <a /uri>link </a><a /uri><i>foo </i></a><a /uri><b><i>bar</i></b></a><a /uri><i> </i></a>" ++
                "<a /uri><i><c>#</c></i></a>\n",
        },
        .{ "[![moon](moon.jpg)](/uri)", "p: <a /uri><img moon.jpg>moon</img></a>\n" },
        .{ "[foo [bar](/uri)](/uri)", "p: [foo <a /uri>bar</a>](/uri)\n" },
        .{
            "[foo *[bar [baz](/uri)](/uri)*](/uri)",
            "p: [foo <i>[bar </i><a /uri><i>baz</i></a><i>](/uri)</i>](/uri)\n",
        },
        .{
            "![[[foo](uri1)](uri2)](uri3)",
            "p: <img uri3>[</img><a uri1><img uri3>foo</img></a><img uri3>](uri2)</img>\n",
        },
        .{ "*[foo*](/uri)", "p: *<a /uri>foo*</a>\n" },
        .{ "[foo *bar](baz*)", "p: <a baz*>foo *bar</a>\n" },
        .{ "*foo [bar* baz]", "p: <i>foo [bar</i> baz]\n" },
        .{ "[foo <bar attr=\"](baz)\">", "p: [foo <h><bar attr=\"](baz)\"></h>\n" },
        .{ "[foo`](/uri)`", "p: [foo<c>](/uri)</c>\n" },
        .{
            "[foo<https://example.com/?search=](uri)>",
            "p: [foo<a https://example.com/?search=](uri)>https://example.com/?search=](uri)</a>\n",
        },
    });
}

test "links by reference" {
    try expectRuns(&.{
        .{ "[foo][bar]\n\n[bar]: /url \"title\"", "p: <a /url \"title\">foo</a>\ndef [bar]: /url \"title\"\n" },
        .{ "[link [foo [bar]]][ref]\n\n[ref]: /uri", "p: <a /uri>link [foo [bar]]</a>\ndef [ref]: /uri\n" },
        .{ "[link \\[bar][ref]\n\n[ref]: /uri", "p: <a /uri>link [bar</a>\ndef [ref]: /uri\n" },
        .{ "[foo [bar](/uri)][ref]\n\n[ref]: /uri", "p: [foo <a /uri>bar</a>]<a /uri>ref</a>\ndef [ref]: /uri\n" },
        .{ "*[foo*][ref]\n\n[ref]: /uri", "p: *<a /uri>foo*</a>\ndef [ref]: /uri\n" },
        .{ "[foo`][ref]`\n\n[ref]: /uri", "p: [foo<c>][ref]</c>\ndef [ref]: /uri\n" },
        .{ "[foo][BaR]\n\n[bar]: /url \"title\"", "p: <a /url \"title\">foo</a>\ndef [bar]: /url \"title\"\n" },
        .{ "[ẞ]\n\n[SS]: /url", "p: <a /url>ẞ</a>\ndef [SS]: /url\n" },
        .{ "[Foo\n  bar]: /url\n\n[Baz][Foo bar]", "def [Foo\\nbar]: /url\np: <a /url>Baz</a>\n" },
        .{ "[foo] [bar]\n\n[bar]: /url \"title\"", "p: [foo] <a /url \"title\">bar</a>\ndef [bar]: /url \"title\"\n" },
        .{
            "[foo]: /url1\n\n[foo]: /url2\n\n[bar][foo]",
            "def [foo]: /url1\ndef [foo]: /url2\np: <a /url1>bar</a>\n",
        },
        .{ "[bar][foo\\!]\n\n[foo!]: /url", "p: [bar][foo!]\ndef [foo!]: /url\n" },
        .{ "[foo][ref[]\n\n[ref[]: /uri", "p: [foo][ref[]\np: [ref[]: /uri\n" },
        .{ "[foo][ref\\[]\n\n[ref\\[]: /uri", "p: <a /uri>foo</a>\ndef [ref\\[]: /uri\n" },
        .{ "[foo][]\n\n[foo]: /url \"title\"", "p: <a /url \"title\">foo</a>\ndef [foo]: /url \"title\"\n" },
        .{ "[*foo* bar][]\n\n[*foo* bar]: /url", "p: <a /url><i>foo</i></a><a /url> bar</a>\ndef [*foo* bar]: /url\n" },
        .{ "[foo] \n[]\n\n[foo]: /url", "p: <a /url>foo</a> []\ndef [foo]: /url\n" },
        .{
            "[[*foo* bar]]\n\n[*foo* bar]: /url",
            "p: [<a /url><i>foo</i></a><a /url> bar</a>]\ndef [*foo* bar]: /url\n",
        },
        .{ "[[bar [foo]\n\n[foo]: /url", "p: [[bar <a /url>foo</a>\ndef [foo]: /url\n" },
        .{ "[foo] bar\n\n[foo]: /url", "p: <a /url>foo</a> bar\ndef [foo]: /url\n" },
        .{ "\\[foo]\n\n[foo]: /url \"title\"", "p: [foo]\ndef [foo]: /url \"title\"\n" },
        .{ "[foo*]: /url\n\n*[foo*]", "def [foo*]: /url\np: *<a /url>foo*</a>\n" },
        .{ "[foo][bar]\n\n[foo]: /url1\n[bar]: /url2", "p: <a /url2>foo</a>\ndef [foo]: /url1\ndef [bar]: /url2\n" },
        .{ "[foo][bar][baz]\n\n[baz]: /url", "p: [foo]<a /url>bar</a>\ndef [baz]: /url\n" },
        .{
            "[foo][bar][baz]\n\n[baz]: /url1\n[bar]: /url2",
            "p: <a /url2>foo</a><a /url1>baz</a>\ndef [baz]: /url1\ndef [bar]: /url2\n",
        },
        .{
            "[foo][bar][baz]\n\n[baz]: /url1\n[foo]: /url2",
            "p: [foo]<a /url1>bar</a>\ndef [baz]: /url1\ndef [foo]: /url2\n",
        },
    });
}

test "images" {
    try expectRuns(&.{
        .{ "![foo](/url \"title\")", "p: <img /url \"title\">foo</img>\n" },
        .{
            "![foo *bar*][]\n\n[foo *bar*]: train.jpg \"train & tracks\"",
            "p: <img train.jpg \"train & tracks\">foo </img><img train.jpg \"train & tracks\"><i>bar</i></img>\n" ++
                "def [foo *bar*]: train.jpg \"train & tracks\"\n",
        },
        .{ "![foo ![bar](/url)](/url2)", "p: <img /url2>foo </img><img /url>bar</img>\n" },
        .{ "![foo [bar](/url)](/url2)", "p: <img /url2>foo </img><a /url><img /url2>bar</img></a>\n" },
        .{
            "My ![foo bar](/path/to/train.jpg  \"title\"   )",
            "p: My <img /path/to/train.jpg \"title\">foo bar</img>\n",
        },
        .{ "![](/url)", "p: \n" },
        .{ "![foo]\n\n[foo]: /url", "p: <img /url>foo</img>\ndef [foo]: /url\n" },
        .{ "!\\[foo]\n\n[foo]: /url", "p: ![foo]\ndef [foo]: /url\n" },
        .{ "\\![foo]\n\n[foo]: /url", "p: !<a /url>foo</a>\ndef [foo]: /url\n" },
    });
}

test "autolinks" {
    try expectRuns(&.{
        .{ "<http://foo.bar.baz>", "p: <a http://foo.bar.baz>http://foo.bar.baz</a>\n" },
        .{
            "<https://foo.bar.baz/test?q=hello&id=22&boolean>",
            "p: <a https://foo.bar.baz/test?q=hello&id=22&boolean>https://foo.bar.baz/test?q=hello&id=22&boolean</a>\n",
        },
        .{ "<irc://foo.bar:2233/baz>", "p: <a irc://foo.bar:2233/baz>irc://foo.bar:2233/baz</a>\n" },
        .{ "<MAILTO:FOO@BAR.BAZ>", "p: <a MAILTO:FOO@BAR.BAZ>MAILTO:FOO@BAR.BAZ</a>\n" },
        .{ "<a+b+c:d>", "p: <a a+b+c:d>a+b+c:d</a>\n" },
        .{ "<made-up-scheme://foo,bar>", "p: <a made-up-scheme://foo,bar>made-up-scheme://foo,bar</a>\n" },
        .{ "<localhost:5001/foo>", "p: <a localhost:5001/foo>localhost:5001/foo</a>\n" },
        .{ "<https://example.com/\\[\\>", "p: <a https://example.com/\\[\\>https://example.com/\\[\\</a>\n" },
        .{ "<foo@bar.example.com>", "p: <a mailto:foo@bar.example.com>foo@bar.example.com</a>\n" },
        .{
            "<foo+special@Bar.baz-bar0.com>",
            "p: <a mailto:foo+special@Bar.baz-bar0.com>foo+special@Bar.baz-bar0.com</a>\n",
        },
        .{ "<foo\\+@bar.example.com>", "p: <foo+@bar.example.com>\n" },
        .{ "<>", "p: <>\n" },
        .{ "< https://foo.bar >", "p: < <a https://foo.bar>https://foo.bar</a> >\n" },
        .{ "<m:abc>", "p: <m:abc>\n" },
        .{ "<foo.bar.baz>", "p: <foo.bar.baz>\n" },
        .{ "<https://foo.bar/baz bim>", "p: <<a https://foo.bar/baz>https://foo.bar/baz</a> bim>\n" },
        .{ "a < b", "p: a < b\n" },
    });
}

test "raw HTML" {
    try expectRuns(&.{
        .{ "<a><bab><c2c>", "p: <h><a><bab><c2c></h>\n" },
        .{ "<a/><b2/>", "p: <h><a/><b2/></h>\n" },
        .{ "<a  /><b2\ndata=\"foo\" >", "p: <h><a  /><b2\ndata=\"foo\" ></h>\n" },
        .{ "Foo <responsive-image src=\"foo.jpg\" />", "p: Foo <h><responsive-image src=\"foo.jpg\" /></h>\n" },
        .{ "<33> <__>", "p: <33> <__>\n" },
        .{ "<a h*#ref=\"hi\">", "p: <a h*#ref=\"hi\">\n" },
        .{ "<a href=\"hi'> <a href=hi'>", "p: <a href=\"hi'> <a href=hi'>\n" },
        .{ "< a><\nfoo><bar/ >\n<foo bar=baz\nbim!bop />", "p: < a>< foo><bar/ > <foo bar=baz bim!bop />\n" },
        .{ "</a></foo >", "p: <h></a></foo ></h>\n" },
        .{ "</a href=\"foo\">", "p: </a href=\"foo\">\n" },
        .{
            "foo <!-- this is a --\ncomment - with hyphens -->",
            "p: foo <h><!-- this is a --\ncomment - with hyphens --></h>\n",
        },
        .{ "foo <!--> foo -->\n\nfoo <!---> foo -->", "p: foo <h><!--></h> foo -->\np: foo <h><!---></h> foo -->\n" },
        .{ "foo <?php echo $a; ?>", "p: foo <h><?php echo $a; ?></h>\n" },
        .{ "foo <!ELEMENT br EMPTY>", "p: foo <h><!ELEMENT br EMPTY></h>\n" },
        .{ "foo <![CDATA[>&<]]>", "p: foo <h><![CDATA[>&<]]></h>\n" },
        .{ "foo <a href=\"&ouml;\">", "p: foo <h><a href=\"&ouml;\"></h>\n" },
        .{ "foo <a href=\"\\*\">", "p: foo <h><a href=\"\\*\"></h>\n" },
        .{ "<a href=\"\\\"\">", "p: <a href=\"\"\">\n" },
        .{ "a <b>bold</b> word", "p: a <h><b></h>bold<h></b></h> word\n" },
    });
}

test "bare addresses" {
    try expectRuns(&.{
        .{ "www.commonmark.org", "p: <a http://www.commonmark.org>www.commonmark.org</a>\n" },
        .{
            "Visit www.commonmark.org/help for more information.",
            "p: Visit <a http://www.commonmark.org/help>www.commonmark.org/help</a> for more information.\n",
        },
        .{
            "Visit www.commonmark.org.\n\nVisit www.commonmark.org/a.b.",
            "p: Visit <a http://www.commonmark.org>www.commonmark.org</a>.\n" ++
                "p: Visit <a http://www.commonmark.org/a.b>www.commonmark.org/a.b</a>.\n",
        },
        .{
            "www.google.com/search?q=Markup+(business)",
            "p: <a http://www.google.com/search?q=Markup+(business)>www.google.com/search?q=Markup+(business)</a>\n",
        },
        .{
            "www.google.com/search?q=Markup+(business)))",
            "p: <a http://www.google.com/search?q=Markup+(business)>www.google.com/search?q=Markup+(business)</a>))\n",
        },
        .{
            "(www.google.com/search?q=Markup+(business))",
            "p: (<a http://www.google.com/search?q=Markup+(business)>www.google.com/search?q=Markup+(business)</a>)\n",
        },
        .{
            "(www.google.com/search?q=Markup+(business)",
            "p: (<a http://www.google.com/search?q=Markup+(business)>www.google.com/search?q=Markup+(business)</a>\n",
        },
        .{
            "www.google.com/search?q=(business))+ok",
            "p: <a http://www.google.com/search?q=(business))+ok>www.google.com/search?q=(business))+ok</a>\n",
        },
        .{
            "www.google.com/search?q=commonmark&hl=en",
            "p: <a http://www.google.com/search?q=commonmark&hl=en>www.google.com/search?q=commonmark&hl=en</a>\n",
        },
        .{
            "www.google.com/search?q=commonmark&hl;",
            "p: <a http://www.google.com/search?q=commonmark>www.google.com/search?q=commonmark</a>&hl;\n",
        },
        .{ "www.commonmark.org/he<lp", "p: <a http://www.commonmark.org/he>www.commonmark.org/he</a><lp\n" },
        .{ "http://commonmark.org", "p: <a http://commonmark.org>http://commonmark.org</a>\n" },
        .{
            "(Visit https://encrypted.google.com/search?q=Markup+(business))",
            "p: (Visit <a https://encrypted.google.com/search?q=Markup+(business)>" ++
                "https://encrypted.google.com/search?q=Markup+(business)</a>)\n",
        },
        .{ "*https://a.example/x*", "p: <a https://a.example/x><i>https://a.example/x</i></a>\n" },
        .{ "See https://a.example/x_y_z.", "p: See <a https://a.example/x_y_z>https://a.example/x_y_z</a>.\n" },
        .{ "xhttps://a.example", "p: xhttps://a.example\n" },
        .{ "`https://a.example`", "p: <c>https://a.example</c>\n" },
        .{ "https://localhost:3000", "p: <a https://localhost:3000>https://localhost:3000</a>\n" },
        .{
            "HTTPS://a.example ftp://b.example",
            "p: <a HTTPS://a.example>HTTPS://a.example</a> <a ftp://b.example>ftp://b.example</a>\n",
        },
        .{
            "www.a_b.c.example www.example.a_b",
            "p: <a http://www.a_b.c.example>www.a_b.c.example</a> www.example.a_b\n",
        },
        .{ "[https://a.example](https://b.example)", "p: <a https://b.example>https://a.example</a>\n" },
        .{ "[see https://a.example](https://b.example)", "p: <a https://b.example>see https://a.example</a>\n" },
        .{ "foo@bar.baz", "p: <a mailto:foo@bar.baz>foo@bar.baz</a>\n" },
        .{ "hello@mail+xyz.example isn't valid", "p: hello@mail+xyz.example isn't valid\n" },
        .{ "a.b-c_d@a.b", "p: <a mailto:a.b-c_d@a.b>a.b-c_d@a.b</a>\n" },
        .{ "a.b-c_d@a.b.", "p: <a mailto:a.b-c_d@a.b>a.b-c_d@a.b</a>.\n" },
        .{ "a.b-c_d@a.b- a.b-c_d@a.b_", "p: a.b-c_d@a.b- a.b-c_d@a.b_\n" },
        .{ "mailto:foo@bar.baz", "p: <a mailto:foo@bar.baz>mailto:foo@bar.baz</a>\n" },
        .{ "xmpp:foo@bar.baz/txt", "p: <a xmpp:foo@bar.baz/txt>xmpp:foo@bar.baz/txt</a>\n" },
        .{ "[a@b.example](/u)", "p: <a /u>a@b.example</a>\n" },
        .{ "Thanks @octocat", "p: Thanks @octocat\n" },
    });
}

test "hard and soft line breaks" {
    try expectRuns(&.{
        .{ "foo  \nbaz", "p: foo\nbaz\n" },
        .{ "foo\\\nbaz", "p: foo\nbaz\n" },
        .{ "foo       \nbaz", "p: foo\nbaz\n" },
        .{ "foo  \n     bar", "p: foo\nbar\n" },
        .{ "foo\\\n     bar", "p: foo\nbar\n" },
        .{ "*foo  \nbar*", "p: <i>foo\nbar</i>\n" },
        .{ "*foo\\\nbar*", "p: <i>foo\nbar</i>\n" },
        .{ "`code  \nspan`", "p: <c>code   span</c>\n" },
        .{ "`code\\\nspan`", "p: <c>code\\ span</c>\n" },
        .{ "<a href=\"foo  \nbar\">", "p: <h><a href=\"foo  \nbar\"></h>\n" },
        .{ "foo\\", "p: foo\\\n" },
        .{ "foo  ", "p: foo\n" },
        .{ "### foo\\", "h3: foo\\\n" },
        .{ "### foo  ", "h3: foo\n" },
        .{ "foo\nbaz", "p: foo baz\n" },
        .{ "foo \n baz", "p: foo baz\n" },
    });
}

test "textual content and characters of every class" {
    try expectRuns(&.{
        .{ "hello $.;'there", "p: hello $.;'there\n" },
        .{ "Foo χρῆν", "p: Foo χρῆν\n" },
        .{ "Multiple     spaces", "p: Multiple     spaces\n" },
        .{ "*a*\u{0E01}", "p: <i>a</i>\u{0E01}\n" },
        .{ "*a*😀 and **b**!", "p: <i>a</i>😀 and <b>b</b>!\n" },
        .{ "*é*", "p: <i>é</i>\n" },
        .{ "a*\u{0E01}*b *€*", "p: a<i>\u{0E01}</i>b <i>€</i>\n" },
        .{ "a\x00b", "p: a\u{FFFD}b\n" },
    });
}

test "the inlines of a table's cells" {
    try expectRuns(&.{
        .{
            "| f\\|oo  |\n| ------ |\n| b `\\|` az |\n| b **\\|** im |",
            "table -\n  | f|oo |\n  | b <c>|</c> az |\n  | b <b>|</b> im |\n",
        },
        .{ "| a<br>b | `c<BR/>` |\n|---|---|", "table -,-\n  | a<h><br></h>b | <c>c<BR/></c> |\n" },
        .{ "| [a](<br>) |\n| - |", "table -\n  | <a br>a</a> |\n" },
    });
}

/// Reads each case's text alone as `content`, against a definition of `[r]`, and compares its
/// sections, as `writeRuns` writes them, after the text.
fn expectInlines(content: Content, cases: []const Case) !void {
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var definitions: Definitions = .empty;
        try definitions.put(a, "r", .{ .url = "/u", .title = "" });
        const text, const expected = case;
        const options: Options = .{ .highlight_extension = false, .emoji_shortcodes = false };
        const sections = try parseInlines(a, text, content, options, &definitions);
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.print("read: {s}\n", .{text});
        const head = out.written().len;
        try writeRuns(a, &out.writer, sections);
        const want = try std.mem.concat(a, u8, &.{ out.written()[0..head], expected });
        try std.testing.expectEqualStrings(want, out.written());
    }
}

/// Checks that the sources of the sections of `text` read alone as `content` are `expected`.
fn expectInlineSources(text: []const u8, content: Content, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sections = try parseInlines(arena.allocator(), text, content, .{}, &.empty);
    const sources = sourcesOf(sections);
    try std.testing.expectEqual(expected.len, sources.len);
    for (expected, sources) |want, source| try std.testing.expectEqualStrings(want, text[source.start..source.end]);
}

test "inlines are read alone as the content of a paragraph or a table's cell" {
    try expectInlines(.paragraph, &.{
        .{ "  a *b*\n   c  ", "a <i>b</i> c" },
        .{ "a  \nb\\\nc", "a\nb\nc" },
        .{ "[x][r] and [y][s]", "<a /u>x</a> and [y][s]" },
        .{ "# a\n- b", "# a - b" },
        .{ "&amp; \\* <https://a.example>", "& * <a https://a.example>https://a.example</a>" },
        .{ " \n\t", "" },
    });
    try expectInlines(.cell, &.{
        .{ " f\\|oo ", "f|oo" },
        .{ "b `\\|` az", "b <c>|</c> az" },
        .{ "a<br>b", "a<h><br></h>b" },
    });
    try expectInlineSources("  a *b*\n c", .paragraph, &.{ "a ", "*b*", "\n", "c" });
    try expectInlineSources(" x \\| `y` ", .cell, &.{ "x \\| ", "`y`" });
}

test "an autolink is read where it starts" {
    try std.testing.expectEqual(Autolink{ .end = 19, .email = false }, autolinkEnd("<https://a.example>", 0).?);
    try std.testing.expectEqual(Autolink{ .end = 16, .email = true }, autolinkEnd("a <me@a.example>", 2).?);
    try std.testing.expectEqual(null, autolinkEnd("<a b:c d>", 0));
    try std.testing.expectEqual(null, autolinkEnd("<me@-a.example>", 0));
    try std.testing.expectEqual(null, autolinkEnd("x<https://a.example>", 0));
}

test "markdownz's own inlines are behind its options" {
    try expectRunsWith(.{}, &.{
        .{ "==mark== :smile: and :+1:", "p: <m>mark</m> <e>smile</e> and <e>+1</e>\n" },
        .{ "a == b == c, ===x===, 10:30:00", "p: a == b == c, ===x===, 10:30:00\n" },
        .{ "# Title {#custom}", "h1: Title {#custom}\n" },
    });
    try expectRunsWith(.{ .underline_extension = true }, &.{
        .{ "__under__ **bold** ___both___", "p: <u>under</u> <b>bold</b> <i><u>both</u></i>\n" },
    });
    try expectRuns(&.{
        .{ "==mark== :smile:", "p: ==mark== :smile:\n" },
        .{ "# Title {custom}", "h1: Title {custom}\n" },
    });
}

/// Checks that the sources of the sections of the first node's text are `expected`, and of the
/// sections the first of them holds, where `nested` is.
fn expectSectionSources(text: []const u8, expected: []const []const u8, nested: ?[]const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const nodes = try parse(arena.allocator(), text, .{});
    const sections = switch (nodes[0].*) {
        .text => |sections| sections,
        .heading => |heading| heading.text,
        .block_quote => |quote| quote.items[0].text,
        .table => |columns| columns[0].values[0],
        else => unreachable,
    };
    const sources = sourcesOf(sections);
    try std.testing.expectEqual(expected.len, sources.len);
    for (expected, sources) |want, source| try std.testing.expectEqualStrings(want, text[source.start..source.end]);
    const inner = nested orelse return;
    const held = switch (sections[0]) {
        .bold, .italic => |held| held,
        .link => |link| link.title,
        else => unreachable,
    };
    const held_sources = sourcesOf(held);
    try std.testing.expectEqual(inner.len, held_sources.len);
    for (inner, held_sources) |want, source| try std.testing.expectEqualStrings(want, text[source.start..source.end]);
}

test "each section knows where it is in the source" {
    try expectSectionSources("a *b* [c](d)\nnext `e`", &.{ "a ", "*b*", " ", "[c](d)", "\n", "next ", "`e`" }, null);
    try expectSectionSources("**a \\* &amp; b**", &.{"**a \\* &amp; b**"}, &.{"a \\* &amp; b"});
    try expectSectionSources("***a** b*", &.{"***a** b*"}, &.{ "**a**", " b" });
    try expectSectionSources("[a *b*][r] x\n\n[r]: /u", &.{ "[a *b*][r]", " x" }, &.{ "a ", "*b*" });
    try expectSectionSources("# x *y* {#id}", &.{ "x ", "*y*" }, null);
    try expectSectionSources(">  a *b*\n> c  \n>d", &.{ "a ", "*b*", "\n", "c", "  \n", "d" }, null);
    try expectSectionSources("| h |\n| - |\n| a\\|*b* |", &.{ "a\\|", "*b*" }, null);
    try expectSectionSources("x www.a.example y@b.example", &.{ "x ", "www.a.example", " ", "y@b.example" }, null);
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
    _ = Characters;
    _ = Inlines;
}
