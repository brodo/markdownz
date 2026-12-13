//! Writes `src/tables.zig`, the tables of Unicode and HTML the inlines are read by, to standard
//! output:
//!
//!     zig run tools/generate_tables.zig -- UnicodeData.txt CaseFolding.txt entities.json > src/tables.zig
//!
//! `UnicodeData.txt` and `CaseFolding.txt` are the Unicode Character Database's, and
//! `entities.json` is the `entities` package's `maps/entities.json`, the names of HTML's named
//! character references without their `;`, each with its characters.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const unicode_data = try cwd.readFileAlloc(init.io, args[1], arena, .unlimited);
    const case_folding = try cwd.readFileAlloc(init.io, args[2], arena, .unlimited);
    const entities = try cwd.readFileAlloc(init.io, args[3], arena, .unlimited);

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const w = &stdout.interface;

    try w.writeAll(
        \\//! Tables of Unicode and HTML the inlines are read by, written by `tools/generate_tables.zig`
        \\//! from the Unicode Character Database and HTML's named character references.
        \\
        \\
    );
    try writeCategories(w, unicode_data);
    try writeCaseFolding(w, arena, case_folding);
    try writeEntities(w, arena, entities);
    try w.flush();
}

/// The ranges of the characters of the general categories P and S, CommonMark's punctuation, and
/// of Zs, its whitespace beyond ASCII's.
fn writeCategories(w: *std.Io.Writer, data: []const u8) !void {
    const Ranges = struct {
        list: [2048][2]u21 = undefined,
        len: usize = 0,

        fn add(ranges: *@This(), first: u21, last: u21) void {
            if (ranges.len > 0 and ranges.list[ranges.len - 1][1] + 1 == first) {
                ranges.list[ranges.len - 1][1] = last;
                return;
            }
            ranges.list[ranges.len] = .{ first, last };
            ranges.len += 1;
        }
    };
    var punctuation: Ranges = .{};
    var whitespace: Ranges = .{};
    var range_first: ?u21 = null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ';');
        const cp = try std.fmt.parseInt(u21, fields.next().?, 16);
        const name = fields.next().?;
        const category = fields.next().?;
        var first = cp;
        if (std.mem.endsWith(u8, name, ", First>")) {
            range_first = cp;
            continue;
        }
        if (std.mem.endsWith(u8, name, ", Last>")) first = range_first.?;
        if (category[0] == 'P' or category[0] == 'S') punctuation.add(first, cp);
        if (std.mem.eql(u8, category, "Zs")) whitespace.add(first, cp);
    }
    try w.writeAll("/// The characters of the general categories P and S, as ranges.\n");
    try writeRanges(w, "punctuation", punctuation.list[0..punctuation.len]);
    try w.writeAll("/// The characters of the general category Zs, as ranges.\n");
    try writeRanges(w, "whitespace", whitespace.list[0..whitespace.len]);
}

fn writeRanges(w: *std.Io.Writer, name: []const u8, ranges: []const [2]u21) !void {
    try w.print("pub const {s} = [_][2]u21{{\n", .{name});
    for (ranges) |r| try w.print("    .{{ 0x{X}, 0x{X} }},\n", .{ r[0], r[1] });
    try w.writeAll("};\n\n");
}

/// The full case folding of each character that has one, its statuses C and F.
fn writeCaseFolding(w: *std.Io.Writer, arena: std.mem.Allocator, data: []const u8) !void {
    try w.writeAll(
        \\/// Each character's full case folding, by character.
        \\pub const case_folding = [_]struct { u21, []const u8 }{
        \\
    );
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitSequence(u8, line, "; ");
        const cp = try std.fmt.parseInt(u21, fields.next().?, 16);
        const status = fields.next().?;
        if (!std.mem.eql(u8, status, "C") and !std.mem.eql(u8, status, "F")) continue;
        var folded: std.ArrayList(u8) = .empty;
        var codes = std.mem.tokenizeScalar(u8, fields.next().?, ' ');
        while (codes.next()) |code| {
            var bytes: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(try std.fmt.parseInt(u21, code, 16), &bytes);
            try folded.appendSlice(arena, bytes[0..len]);
        }
        try w.print("    .{{ 0x{X}, \"", .{cp});
        try writeString(w, folded.items);
        try w.writeAll("\" },\n");
    }
    try w.writeAll("};\n\n");
}

/// HTML's named character references, by name.
fn writeEntities(w: *std.Io.Writer, arena: std.mem.Allocator, data: []const u8) !void {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
    const map = parsed.object;
    const names = try arena.dupe([]const u8, map.keys());
    std.mem.sort([]const u8, names, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    try w.writeAll(
        \\/// HTML's named character references, without their `;`, by name.
        \\pub const entities = [_]struct { []const u8, []const u8 }{
        \\
    );
    for (names) |name| {
        try w.print("    .{{ \"{s}\", \"", .{name});
        try writeString(w, map.get(name).?.string);
        try w.writeAll("\" },\n");
    }
    try w.writeAll("};\n");
}

/// `bytes` as the inside of a Zig string literal: what is not printable ASCII as `\u{…}`.
fn writeString(w: *std.Io.Writer, bytes: []const u8) !void {
    var view = std.unicode.Utf8View.initUnchecked(bytes).iterator();
    while (view.nextCodepoint()) |cp| switch (cp) {
        '"', '\\' => try w.print("\\{c}", .{@as(u8, @intCast(cp))}),
        0x20...0x21, 0x23...0x5B, 0x5D...0x7E => try w.writeByte(@intCast(cp)),
        else => try w.print("\\u{{{X}}}", .{cp}),
    };
}
