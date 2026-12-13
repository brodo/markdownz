# markdownz

`markdownz` is a Markdown parser for Zig 0.17.0+. It provides:

- `markdown`: dependency-free parser and AST
- `markdown-html`: optional HTML renderer
- `markdown-term`: optional terminal renderer for CLIs and TUIs
- Optional DVUI, Vaxis, and http.zig examples

## Installation

```sh
zig fetch --save git+https://github.com/StaffinityAI/markdownz
```

Add the modules you need in `build.zig`:

```zig
const markdown_dep = b.dependency("markdown", .{
    .target = target,
    .optimize = optimize,
    .terminal = true, // only needed for markdown-term
});

const imports: []const std.Build.Module.Import = &.{
    .{ .name = "markdown", .module = markdown_dep.module("markdown") },
    .{ .name = "markdown-html", .module = markdown_dep.module("markdown-html") },
    .{ .name = "markdown-term", .module = markdown_dep.module("markdown-term") },
};
```

Import only `markdown` if HTML rendering is not needed. The separate renderer module adds no code to parser-only consumers.

`markdown-term` depends on [uucode](https://github.com/jacobsandlund/uucode) and is only exposed with `.terminal = true`. uucode is a lazy dependency, so builds without the terminal module never fetch it.

To share a uucode module you already have, for example the one given to libvaxis, pass `.external_uucode = true` and add the import yourself:

```zig
const markdown_dep = b.dependency("markdown", .{
    .target = target,
    .optimize = optimize,
    .terminal = true,
    .external_uucode = true,
});
markdown_dep.module("markdown-term").addImport("uucode", uucode_module);
```

The external module must include the `east_asian_width`, `grapheme_break`, `general_category`, and `is_emoji_presentation` fields. These are the fields libvaxis requires as well.

## Parsing

```zig
const std = @import("std");
const markdown = @import("markdown");

var arena = std.heap.ArenaAllocator.init(allocator);
defer arena.deinit();

const source = "# Hello\nMarkdown with **bold text**.";
const nodes = try markdown.parse(arena.allocator(), source, .{});
```

The returned AST and its slices remain valid while both the supplied allocator and source buffer are alive. An arena allocator is recommended for complete documents.

The parts of the reading are exported as well:

- `markdown.parseInlines(arena, text, .paragraph, options, &definitions)` reads a text alone as the inlines of a paragraph's or a heading's content (`.cell` for a table's cell's), against the link reference definitions given (`&.empty` for none); `markdown.sourcesOf` says where each section is in the text.
- `markdown.Characters` holds the classes of characters emphasis is read by (`before`, `after`, `classOf`), the reading and decoding of a reference to a character (`reference`, `entity`, `unescape`) and the normalizing of a link label (`normalizeLabel`).
- `markdown.autolinkEnd(text, i)` reads the autolink `<…>` that starts at `i`: where it ends and whether it is an email address.

Parser options:

```zig
const options: markdown.Options = .{
    .mode = .loose,
    .underline_extension = true,
    .highlight_extension = true,
    .emoji_shortcodes = true,
    .heading_ids = true,
};
```

## HTML Rendering

Render a complete document into an allocated buffer:

```zig
const html = @import("markdown-html");

const document = try html.renderAlloc(allocator, nodes, .{
    .title = "Example",
});
defer allocator.free(document);
```

Use `html.render(writer, nodes, options)` to stream directly to an `std.Io.Writer`. Set `.document = false` for an HTML fragment. Content and attributes are HTML-escaped.

`html.renderText(allocator, writer, source, options)` parses and renders in one call, with parser options in `.parse`. `markdown-html` re-exports the parser as `html.markdown`, so it is the only module an HTML app needs to import.

## Terminal Rendering

Write a document as terminal text, word-wrapped to a width:

```zig
const term = @import("markdown-term");

try term.render(allocator, writer, nodes, .{
    .width = 80,
    .color = true, // false for plain text without escape sequences
});
```

Styled output uses SGR escape sequences and OSC 8 hyperlinks. `term.renderAlloc` returns the output in an allocated buffer.

`term.renderText` parses and renders in one call, with parser options in `.parse`:

```zig
try term.renderText(allocator, writer, source, .{
    .width = 80,
    .parse = .{ .underline_extension = true },
});
```

`markdown-term` re-exports the parser as `term.markdown`, so it is the only module a terminal app needs to import.

Parsing fails only with `error.OutOfMemory`; malformed markdown is kept as text. `term.render`, `term.renderText` and `html.renderText` return `RenderError`, which is `error{OutOfMemory} || std.Io.Writer.Error`. `html.render` does not allocate and returns only `std.Io.Writer.Error`. `renderAlloc` fails only with `error.OutOfMemory`.

TUIs can use the steps behind `render` directly:

- `term.build(arena, nodes)` returns a `Document` of styled blocks.
- `term.Layout` stores the row offset and `BlockLayout` of every block, and finds the first visible block for a scroll position. It recomputes when the blocks, width, image height or measure function change. Call `invalidate` when block contents or the measure's results change in place.
- `term.paintBlock(region, block, block_layout, skipped_rows, measure)` draws the visible rows of a block onto a `Region` of any `Surface`, which receives cells through one callback. `block_layout` comes from `layout.blocks.items[i]` or `term.layoutBlock`, measured for `region.width`.
- `term.paintPrefix` draws only a block's quote bars and list indent and returns the region for its content, for blocks a TUI draws itself, such as images.
- `term.Measure` returns grapheme widths. The default uses Unicode properties from uucode. Pass the TUI library's width function so wrapping matches what it draws.

The Vaxis example shows a Surface and Measure for libvaxis. It builds libvaxis with its own `external_uucode` option so both use one uucode module.

## Supported Syntax

Blocks are read as [CommonMark 0.31.2](https://spec.commonmark.org/0.31.2/) reads them, with the
tables and task lists of [GitHub Flavored Markdown](https://github.github.com/gfm/):

- ATX and setext headings, with custom IDs on ATX headings (`# Heading {id}`)
- Paragraphs over lines, with lazy continuation lines, and thematic breaks
- Indented code blocks, and fenced code blocks of backticks or tildes with info strings
- Block quotes and lists that hold any blocks, tight or loose, with every list marker
- Task list items, `[ ]`, `[x]` and `[X]`
- HTML blocks, of each of CommonMark's seven kinds
- Link reference definitions, over one line or several
- Tables with column alignment
- LF, CRLF and CR line endings, and tabs as CommonMark expands them

Each node knows where it starts and ends in the text it was read from (`sourceOf`,
`elementSourceOf`).

Inlines are read as CommonMark 0.31.2 reads them too, with GitHub's strikethrough and
autolinks as cmark-gfm reads them:

- Backslash escapes, and entity and numeric character references
- Code spans
- Emphasis and strong emphasis by CommonMark's delimiter runs, nested as it nests them
- Strikethrough between one tilde or two
- Links and images, inline and by reference (full, collapsed and shortcut), with titles
- Autolinks (`<https://…>`, `<a@b.c>`), and bare addresses (`www.…`, `https://…`, `a@b.c`)
- Raw HTML, kept as written
- Hard and soft line breaks

The source of each inline is given by `sourcesOf`. markdownz's own inlines are options:
highlight (`==text==`, `highlight_extension`) and emoji shortcodes (`:name:`,
`emoji_shortcodes`) are on by default, underline (`__text__`, `underline_extension`) is off, and
`heading_ids` takes custom IDs on ATX headings. With the first two off, inlines are read as
CommonMark with GitHub's extensions.

## Examples

Run the DVUI graphical viewer:

```sh
zig build run-gui -Ddvui=true
```

Render Markdown to standard output:

```sh
zig build run-cli -Dterminal=true -- [--width N] [--color auto|always|never] [file.md]
```

Run the Vaxis terminal viewer:

```sh
zig build run-tui -Dvaxis=true
```

Run the http.zig web example, then open `http://localhost:8801/`:

```sh
zig build run-web -Dhttp=true
```

DVUI, Vaxis, http.zig, and uucode are lazy dependencies and are fetched only when their option is enabled. `-Dvaxis=true` also enables `-Dterminal`. The DVUI and Vaxis viewers also accept a Markdown file after `--`.

## Testing

```sh
zig build test
zig build test -Dterminal=true
zig build test -Doptimize=ReleaseSafe
zig build test-compile -Dtarget=x86_64-linux-gnu
```

`zig build ci` runs what CI runs: a formatting check, the tests above, and the tests and examples with every option enabled.

Licensed under the MIT License.
