//! Reads the documents named on the command line and follows `include::` (L6),
//! giving the document set and its blocks in reading order. The reading itself is
//! left to a `fs` value, so the tests need no files.

const std = @import("std");
const scan = @import("scan.zig");
const parse = @import("parse.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Document = types.Document;
const Block = types.Block;
const Diagnostics = types.Diagnostics;

pub const Set = struct {
    /// In the order they were first read: a document, then what it includes.
    docs: []const Document,
    /// Every labeled block of the set in reading order: a block of an including
    /// document that comes after an include follows the included document's blocks.
    blocks: []const Block,
    /// Whether any document of the set is a companion (R1).
    companion: bool = false,
    /// Every quote of the set in reading order (Q1), with its path joined to its document's.
    quotes: []const types.Quote = &.{},
    /// The labeled blocks and the quotes together, in reading order, for `litmus blocks` (B1).
    listed: []const Listed = &.{},
};

/// A labeled block or a quote, by its index in the set's `blocks` or `quotes`.
pub const Listed = union(enum) { block: u32, quote: u32 };

/// `.adoc`, `.asciidoc` and `.asc` are asciidoc, and `.md` is Markdown.
pub fn formatOf(path: []const u8) ?types.Format {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".adoc") or std.mem.eql(u8, ext, ".asciidoc") or std.mem.eql(u8, ext, ".asc")) return .asciidoc;
    if (std.mem.eql(u8, ext, ".md")) return .markdown;
    return null;
}

/// Joins `rel` to the directory `dir` and removes `.` and `..` parts. An absolute `rel`
/// stands alone, and an absolute result keeps its leading `/` (N2), with nothing above
/// the root.
pub fn joinPath(arena: Allocator, dir: []const u8, rel: []const u8) ![]const u8 {
    const from_root = std.mem.startsWith(u8, rel, "/");
    const absolute = from_root or std.mem.startsWith(u8, dir, "/");
    var parts: std.ArrayList([]const u8) = .empty;
    inline for (.{ if (from_root) "" else dir, rel }) |path| {
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..") and parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (std.mem.eql(u8, part, "..") and absolute) {
                continue;
            } else {
                try parts.append(arena, part);
            }
        }
    }
    const joined = try std.mem.join(arena, "/", parts.items);
    return if (absolute) std.mem.concat(arena, u8, &.{ "/", joined }) else joined;
}

fn dirOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse "";
}

const Loader = struct {
    arena: Allocator,
    fs: *anyopaque,
    read: *const fn (fs: *anyopaque, arena: Allocator, path: []const u8) ?[]const u8,
    diags: *Diagnostics,
    docs: std.ArrayList(Document) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    quotes: std.ArrayList(types.Quote) = .empty,
    listed: std.ArrayList(Listed) = .empty,
    /// The documents of the set by path, with whether they are still being read.
    seen: std.StringHashMapUnmanaged(Seen) = .empty,
    /// The style files already found to exist (C12).
    styles: std.StringHashMapUnmanaged(void) = .empty,
    companion: bool = false,

    const Seen = struct { doc: u32, reading: bool };
    const From = struct { doc: u32, line: u32 };

    fn visit(self: *Loader, path: []const u8, from: ?From, inherited: ?[]const u8) !void {
        if (self.seen.get(path)) |seen| {
            const at: From = from orelse .{ .doc = seen.doc, .line = 0 };
            if (seen.reading) {
                try self.diags.add(at.doc, at.line, "C10: {s} includes itself", .{path});
            } else {
                try self.diags.add(at.doc, at.line, "C10: {s} is in the document set twice", .{path});
            }
            return;
        }
        const index: u32 = @intCast(self.docs.items.len);
        const format = formatOf(path);
        const text = if (format != null) self.read(self.fs, self.arena, path) else null;
        const lines = if (text) |bytes| try scan.splitLines(self.arena, bytes) else &[0][]const u8{};
        try self.docs.append(self.arena, .{ .path = path, .format = format orelse .asciidoc, .lines = lines, .dir = dirOf(path), .final_newline = text == null or text.?.len == 0 or text.?[text.?.len - 1] == '\n' });
        try self.seen.put(self.arena, path, .{ .doc = index, .reading = true });
        defer self.seen.getPtr(path).?.reading = false;
        if (text == null) {
            const at: From = from orelse .{ .doc = index, .line = 0 };
            if (format == null) {
                try self.diags.add(at.doc, at.line, "C10: {s} is not a .adoc, .asciidoc, .asc or .md document", .{path});
            } else {
                try self.diags.add(at.doc, at.line, "C10: cannot read {s}", .{path});
            }
            return;
        }
        const parsed = try parse.parse(self.arena, index, self.docs.items[index], self.diags);
        // L10: the document's own style, or the one it inherits. C12: the file must exist.
        var style = inherited;
        if (parsed.style) |own| {
            const joined = try joinPath(self.arena, self.docs.items[index].dir, own.path);
            if (!self.styles.contains(joined)) {
                if (self.read(self.fs, self.arena, joined) == null) {
                    try self.diags.add(index, own.line, "C12: the style file {s} does not exist", .{joined});
                } else try self.styles.put(self.arena, joined, {});
            }
            style = joined;
        }
        self.docs.items[index].style = style;
        self.docs.items[index].companion = parsed.companion;
        if (parsed.companion) self.companion = true;
        // Blocks, quotes and includes, in the order of the document.
        var b: usize = 0;
        var q: usize = 0;
        var i: usize = 0;
        const end = std.math.maxInt(u32);
        while (b < parsed.blocks.len or q < parsed.quotes.len or i < parsed.includes.len) {
            const block_at = if (b < parsed.blocks.len) parsed.blocks[b].first_line else end;
            const quote_at = if (q < parsed.quotes.len) parsed.quotes[q].first_line else end;
            const include_at = if (i < parsed.includes.len) parsed.includes[i].line else end;
            if (block_at < quote_at and block_at < include_at) {
                try self.listed.append(self.arena, .{ .block = @intCast(self.blocks.items.len) });
                try self.blocks.append(self.arena, parsed.blocks[b]);
                b += 1;
            } else if (quote_at < include_at) {
                // Q1: the path is relative to the document, like an include.
                var quote = parsed.quotes[q];
                quote.path = try joinPath(self.arena, self.docs.items[index].dir, quote.written);
                try self.listed.append(self.arena, .{ .quote = @intCast(self.quotes.items.len) });
                try self.quotes.append(self.arena, quote);
                q += 1;
            } else {
                const include = parsed.includes[i];
                i += 1;
                const child = try joinPath(self.arena, self.docs.items[index].dir, include.path);
                try self.visit(child, .{ .doc = index, .line = include.line }, style);
            }
        }
    }
};

/// Loads the document set. `fs.read(arena, path)` gives a file's text or null.
pub fn load(arena: Allocator, fs: anytype, paths: []const []const u8, diags: *Diagnostics) !Set {
    const Fs = @typeInfo(@TypeOf(fs)).pointer.child;
    const Thunk = struct {
        fn read(ptr: *anyopaque, a: Allocator, path: []const u8) ?[]const u8 {
            const real: *Fs = @ptrCast(@alignCast(ptr));
            return real.read(a, path);
        }
    };
    var loader: Loader = .{ .arena = arena, .fs = fs, .read = Thunk.read, .diags = diags };
    for (paths) |path| try loader.visit(try joinPath(arena, "", path), null, null);
    return .{ .docs = loader.docs.items, .blocks = loader.blocks.items, .companion = loader.companion, .quotes = loader.quotes.items, .listed = loader.listed.items };
}

// Tests ----------------------------------------------------------------------

const t = std.testing;

const MemoryFs = struct {
    files: []const [2][]const u8,

    fn read(self: *MemoryFs, _: Allocator, path: []const u8) ?[]const u8 {
        for (self.files) |file| if (std.mem.eql(u8, file[0], path)) return file[1];
        return null;
    }
};

fn expectDiag(diags: Diagnostics, doc: u32, line: u32, needle: []const u8) !void {
    for (diags.list.items) |d| {
        if (d.doc == doc and d.line == line and std.mem.indexOf(u8, d.message, needle) != null) return;
    }
    for (diags.list.items) |d| std.debug.print("  {d}:{d}: {s}\n", .{ d.doc, d.line, d.message });
    return error.MissingDiagnostic;
}

test "L6: includes are followed at their position, depth first, relative to the includer" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: MemoryFs = .{ .files = &.{
        .{ "book/main.adoc", "… :file: m1\n----\n----\ninclude::part/one.adoc[]\n… :file: m2\n----\n----\ninclude::two.adoc[]\n" },
        .{ "book/part/one.adoc", "… :file: o1\n----\n----\ninclude::../three.adoc[]\n… :file: o2\n----\n----\n" },
        .{ "book/two.adoc", "… :file: t1\n----\n----\n" },
        .{ "book/three.adoc", "… :file: h1\n----\n----\n" },
        .{ "other.md", "… :file: x1\n```\n```\n" },
    } };
    var diags = Diagnostics.init(a);
    const set = try load(a, &fs, &.{ "book/main.adoc", "./other.md" }, &diags);
    try t.expectEqual(0, diags.list.items.len);
    const want = [_][]const u8{ "m1", "o1", "h1", "o2", "m2", "t1", "x1" };
    try t.expectEqual(want.len, set.blocks.len);
    for (want, set.blocks) |w, block| try t.expectEqualStrings(w, block.label.file);
    const docs = [_][]const u8{ "book/main.adoc", "book/part/one.adoc", "book/three.adoc", "book/two.adoc", "other.md" };
    try t.expectEqual(docs.len, set.docs.len);
    for (docs, set.docs) |w, doc| try t.expectEqualStrings(w, doc.path);
    try t.expectEqual(types.Format.markdown, set.docs[4].format);
    try t.expectEqual(2, set.blocks[2].label.doc);
}

test "Q1: quotes are in reading order, with paths relative to their document" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: MemoryFs = .{ .files = &.{
        .{ "book/main.adoc", "… :quote: ../src/a.zig\n----\nx\n----\ninclude::part/one.adoc[]\n… :file: m\n----\n----\n" },
        .{ "book/part/one.adoc", "… :quote: b.zig\n----\ny\n----\n" },
    } };
    var diags = Diagnostics.init(a);
    const set = try load(a, &fs, &.{"book/main.adoc"}, &diags);
    try t.expectEqual(0, diags.list.items.len);
    try t.expectEqual(2, set.quotes.len);
    try t.expectEqualStrings("src/a.zig", set.quotes[0].path);
    try t.expectEqualStrings("../src/a.zig", set.quotes[0].written);
    try t.expectEqualStrings("book/part/b.zig", set.quotes[1].path);
    try t.expectEqual(1, set.quotes[1].doc);
    try t.expectEqual(3, set.listed.len);
    try t.expectEqual(Listed{ .quote = 0 }, set.listed[0]);
    try t.expectEqual(Listed{ .quote = 1 }, set.listed[1]);
    try t.expectEqual(Listed{ .block = 0 }, set.listed[2]);
}

test "C10: a document that includes itself, directly or through others" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: MemoryFs = .{ .files = &.{
        .{ "a.adoc", "include::a.adoc[]\n" },
        .{ "b.adoc", "x\ninclude::c.adoc[]\n" },
        .{ "c.adoc", "include::b.adoc[]\n" },
    } };
    var diags = Diagnostics.init(a);
    _ = try load(a, &fs, &.{ "a.adoc", "b.adoc" }, &diags);
    try expectDiag(diags, 0, 1, "includes itself");
    try expectDiag(diags, 2, 1, "includes itself");
    try t.expectEqual(2, diags.list.items.len);
}

test "C10: a document in the set twice" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: MemoryFs = .{ .files = &.{
        .{ "a.adoc", "include::sub/b.adoc[]\ninclude::sub/../sub/b.adoc[]\n" },
        .{ "sub/b.adoc", "" },
    } };
    var diags = Diagnostics.init(a);
    _ = try load(a, &fs, &.{ "a.adoc", "sub/b.adoc", "a.adoc" }, &diags);
    try expectDiag(diags, 0, 2, "twice");
    try expectDiag(diags, 1, 0, "twice");
    try expectDiag(diags, 0, 0, "twice");
    try t.expectEqual(3, diags.list.items.len);
}

test "C10: a missing document, and a document of an unknown kind" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: MemoryFs = .{ .files = &.{
        .{ "a.adoc", "include::gone.adoc[]\ninclude::notes.txt[]\n" },
        .{ "notes.txt", "" },
    } };
    var diags = Diagnostics.init(a);
    const set = try load(a, &fs, &.{ "a.adoc", "missing.md" }, &diags);
    try expectDiag(diags, 0, 1, "cannot read gone.adoc");
    try expectDiag(diags, 0, 2, "notes.txt is not");
    try expectDiag(diags, 3, 0, "cannot read missing.md");
    try t.expectEqual(4, set.docs.len);
}

test "L10, C12: a style is inherited by included documents, unless they name their own" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: MemoryFs = .{ .files = &.{
        .{ "book/main.adoc", ":litmus-style: style.md\ninclude::part/one.adoc[]\ninclude::two.adoc[]\n" },
        .{ "book/part/one.adoc", ":litmus-style: ../other.md\n" },
        .{ "book/two.adoc", "" },
        .{ "book/style.md", "# Style" },
        .{ "book/other.md", "# Other" },
        .{ "plain.adoc", ":litmus-companion:\n" },
    } };
    var diags = Diagnostics.init(a);
    const set = try load(a, &fs, &.{ "book/main.adoc", "plain.adoc" }, &diags);
    try t.expectEqual(0, diags.list.items.len);
    try t.expectEqualStrings("book/style.md", set.docs[0].style.?);
    try t.expectEqualStrings("book/other.md", set.docs[1].style.?);
    try t.expectEqualStrings("book/style.md", set.docs[2].style.?);
    try t.expect(set.docs[3].style == null);
    // R1: one companion makes the set a companion.
    try t.expect(set.docs[3].companion);
    try t.expect(set.companion);

    var missing: MemoryFs = .{ .files = &.{.{ "a.adoc", "\n:litmus-style: gone.md\n" }} };
    var diags2 = Diagnostics.init(a);
    _ = try load(a, &missing, &.{"a.adoc"}, &diags2);
    try expectDiag(diags2, 0, 2, "C12");
}

test "formatOf and joinPath" {
    try t.expectEqual(types.Format.asciidoc, formatOf("a/b.asciidoc").?);
    try t.expectEqual(types.Format.asciidoc, formatOf("b.asc").?);
    try t.expectEqual(types.Format.markdown, formatOf("b.md").?);
    try t.expect(formatOf("b.txt") == null);
    try t.expect(formatOf("adoc") == null);
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expectEqualStrings("a/c.adoc", try joinPath(a, "a/b", "../c.adoc"));
    try t.expectEqualStrings("../x", try joinPath(a, "", "../x"));
    try t.expectEqualStrings("x", try joinPath(a, "", "./x"));
    // N2: an absolute document path stays absolute.
    try t.expectEqualStrings("/tmp/doc.adoc", try joinPath(a, "", "/tmp/./doc.adoc"));
    try t.expectEqualStrings("/a/c.adoc", try joinPath(a, "/a/b", "../c.adoc"));
    try t.expectEqualStrings("/x", try joinPath(a, "", "/../x"));
    try t.expectEqualStrings("/y.adoc", try joinPath(a, "rel/dir", "/y.adoc"));
    try t.expectEqualStrings("/", try joinPath(a, "", "/"));
}
