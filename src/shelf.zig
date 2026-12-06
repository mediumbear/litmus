//! The shelf (K1 to K8, C13 to C15): the books of one project, which share one source
//! root. This file reads the shelf and checks that the books keep to their own documents
//! and files. No IO.

const std = @import("std");
const types = @import("types.zig");
const scan = @import("scan.zig");
const docset = @import("docset.zig");

const Allocator = std.mem.Allocator;

/// K1: the shelf is this file, in the current directory.
pub const file_name = "litmus.shelf";

pub const Book = struct {
    id: []const u8,
    /// The main document, from the current directory, which is the shelf's own.
    path: []const u8,
    /// The line of the shelf that names it.
    line: u32,
};

/// A problem of the shelf, at a line of it.
pub const Problem = struct { line: u32, message: []const u8 };

pub const Parsed = struct { books: []const Book, problems: []const Problem };

const blank = " \t\r";

fn idOk(id: []const u8) bool {
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return id.len > 0;
}

/// K1, C13: the books the shelf names, in its order.
pub fn parse(arena: Allocator, text: []const u8) !Parsed {
    var books: std.ArrayList(Book) = .empty;
    var problems: std.ArrayList(Problem) = .empty;
    for (try scan.splitLines(arena, text), 1..) |raw, n| {
        const line = std.mem.trim(u8, raw, blank);
        if (line.len == 0 or line[0] == '#') continue;
        const number: u32 = @intCast(n);
        const id_end = std.mem.indexOfAny(u8, line, blank) orelse line.len;
        const id = line[0..id_end];
        const path = std.mem.trim(u8, line[id_end..], blank);
        if (!idOk(id)) {
            try problems.append(arena, .{ .line = number, .message = try std.fmt.allocPrint(arena, "C13: the id {s} may hold only letters, digits, '-' and '_'", .{id}) });
            continue;
        }
        if (path.len == 0) {
            try problems.append(arena, .{ .line = number, .message = try std.fmt.allocPrint(arena, "C13: the book {s} names no main document", .{id}) });
            continue;
        }
        if (find(books.items, id)) |earlier| {
            try problems.append(arena, .{ .line = number, .message = try std.fmt.allocPrint(arena, "C13: the id {s} is already the book of line {d}", .{ id, earlier.line }) });
            continue;
        }
        try books.append(arena, .{ .id = id, .path = try docset.joinPath(arena, "", path), .line = number });
    }
    return .{ .books = books.items, .problems = problems.items };
}

pub fn find(books: []const Book, id: []const u8) ?Book {
    for (books) |book| if (std.mem.eql(u8, book.id, id)) return book;
    return null;
}

/// The book whose main document is `document`, a path from the current directory.
pub fn bookOf(arena: Allocator, books: []const Book, document: []const u8) !?Book {
    const path = try docset.joinPath(arena, "", document);
    for (books) |book| if (std.mem.eql(u8, book.path, path)) return book;
    return null;
}

/// K4: where a book's map is, under `DIR` or, for a companion, the current directory.
pub fn mapPath(arena: Allocator, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, ".litmus/maps/{s}", .{id});
}

/// K2: a book's title is its main document's: the first `= ` line of asciidoc, or `# `
/// line of Markdown.
pub fn title(format: types.Format, lines: []const []const u8) ?[]const u8 {
    const mark = if (format == .asciidoc) "= " else "# ";
    for (lines) |line| {
        if (std.mem.startsWith(u8, line, mark)) return std.mem.trim(u8, line[mark.len..], blank);
    }
    return null;
}

/// What the checks of C14 and C15 need of a book: its documents, its labeled blocks, and
/// whether it is a companion, which owns nothing.
pub const Loaded = struct {
    book: Book,
    docs: []const types.Document,
    blocks: []const types.Block,
    companion: bool,
};

/// C14, C15: no document is in two books, and no file is tangled by two books that are
/// not companions (K5). Each problem is at the line of the later book.
pub fn check(arena: Allocator, books: []const Loaded) ![]const Problem {
    var problems: std.ArrayList(Problem) = .empty;
    var doc_owner: std.StringHashMapUnmanaged(u32) = .empty;
    var file_owner: std.StringHashMapUnmanaged(u32) = .empty;
    for (books, 0..) |loaded, i| {
        const index: u32 = @intCast(i);
        for (loaded.docs) |doc| {
            const slot = try doc_owner.getOrPut(arena, doc.path);
            if (!slot.found_existing) {
                slot.value_ptr.* = index;
            } else if (slot.value_ptr.* != index) {
                try problems.append(arena, .{ .line = loaded.book.line, .message = try std.fmt.allocPrint(arena, "C14: {s} is in the books {s} and {s}", .{ doc.path, books[slot.value_ptr.*].book.id, loaded.book.id }) });
            }
        }
        if (loaded.companion) continue;
        for (loaded.blocks) |block| {
            const slot = try file_owner.getOrPut(arena, block.label.file);
            if (!slot.found_existing) {
                slot.value_ptr.* = index;
            } else if (slot.value_ptr.* != index) {
                // Once for each file and book, not once for each of its blocks.
                const message = try std.fmt.allocPrint(arena, "C15: {s} is tangled by the books {s} and {s}", .{ block.label.file, books[slot.value_ptr.*].book.id, loaded.book.id });
                const seen = for (problems.items) |p| {
                    if (std.mem.eql(u8, p.message, message)) break true;
                } else false;
                if (!seen) try problems.append(arena, .{ .line = loaded.book.line, .message = message });
            }
        }
    }
    return problems.items;
}

// Tests ----------------------------------------------------------------------

const t = std.testing;

test "K1, C13: the shelf names books by id and main document" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const parsed = try parse(a, "# id      main document\n" ++
        "vm        doc/vm/book.adoc\n" ++
        "\n" ++
        "live\t./doc/live/book.adoc\n" ++
        "bad!      doc/x.adoc\n" ++
        "lonely\n" ++
        "vm        doc/again.adoc\n");
    try t.expectEqual(2, parsed.books.len);
    try t.expectEqualStrings("vm", parsed.books[0].id);
    try t.expectEqualStrings("doc/vm/book.adoc", parsed.books[0].path);
    try t.expectEqual(2, parsed.books[0].line);
    try t.expectEqualStrings("doc/live/book.adoc", parsed.books[1].path);
    try t.expectEqual(3, parsed.problems.len);
    try t.expectEqual(5, parsed.problems[0].line);
    try t.expect(std.mem.indexOf(u8, parsed.problems[1].message, "names no main document") != null);
    try t.expect(std.mem.indexOf(u8, parsed.problems[2].message, "line 2") != null);
    try t.expectEqualStrings("doc/live/book.adoc", (try bookOf(a, parsed.books, "doc/./live/book.adoc")).?.path);
    try t.expect(try bookOf(a, parsed.books, "doc/other.adoc") == null);
}

test "K2: a book's title" {
    try t.expectEqualStrings("The Hop VM", title(.asciidoc, &.{ "// a comment", "= The Hop VM", ":toc:" }).?);
    try t.expectEqualStrings("Guide", title(.markdown, &.{"# Guide"}).?);
    try t.expect(title(.asciidoc, &.{"== Not a title"}) == null);
}

fn testBlock(file: []const u8) types.Block {
    return .{ .label = .{ .doc = 0, .line = 1, .name = null, .file = file, .executable = false }, .first_line = 3, .lines = &.{}, .commands = &.{} };
}

fn testDoc(path: []const u8) types.Document {
    return .{ .path = path, .format = .asciidoc, .lines = &.{}, .dir = "" };
}

test "C14, C15: books keep to their own documents and files, and companions own nothing" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const books = [_]Loaded{
        .{ .book = .{ .id = "vm", .path = "vm.adoc", .line = 1 }, .docs = &.{ testDoc("vm.adoc"), testDoc("shared.adoc") }, .blocks = &.{ testBlock("src/vm.zig"), testBlock("src/vm.zig") }, .companion = false },
        .{ .book = .{ .id = "live", .path = "live.adoc", .line = 2 }, .docs = &.{ testDoc("live.adoc"), testDoc("shared.adoc") }, .blocks = &.{ testBlock("src/vm.zig"), testBlock("src/live.zig") }, .companion = false },
        .{ .book = .{ .id = "notes", .path = "notes.adoc", .line = 3 }, .docs = &.{testDoc("notes.adoc")}, .blocks = &.{testBlock("src/vm.zig")}, .companion = true },
    };
    const problems = try check(a, &books);
    try t.expectEqual(2, problems.len);
    try t.expectEqual(2, problems[0].line);
    try t.expectEqualStrings("C14: shared.adoc is in the books vm and live", problems[0].message);
    try t.expectEqualStrings("C15: src/vm.zig is tangled by the books vm and live", problems[1].message);
}
