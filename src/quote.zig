//! Quotes (Q3 to Q6): finding a quote's lines in its file, and refreshing a quote that
//! the file has moved away from. No IO.

const std = @import("std");
const types = @import("types.zig");
const scan = @import("scan.zig");
const diff = @import("diff.zig");
const untangle = @import("untangle.zig");

const Allocator = std.mem.Allocator;
const Quote = types.Quote;

/// A run of a quote's lines between elisions (Q3), as indices into the quote's lines.
pub const Part = struct { start: u32, len: u32 };

/// A quote's parts, and whether an elision comes before the first or after the last.
pub const Shape = struct {
    parts: []const Part,
    leading: bool,
    trailing: bool,
};

/// Q3: in a quote, every Litmus command is an elision, and so is a `…` alone on its
/// line, since an elision's text may be empty.
pub fn isElision(line: []const u8) bool {
    if (scan.commandOf(line) != null) return true;
    return std.mem.eql(u8, std.mem.trimStart(u8, line, " \t"), "\u{2026}");
}

pub fn shape(arena: Allocator, lines: []const []const u8) !Shape {
    var parts: std.ArrayList(Part) = .empty;
    var start: ?u32 = null;
    for (lines, 0..) |line, n| {
        const i: u32 = @intCast(n);
        if (isElision(line)) {
            if (start) |s| try parts.append(arena, .{ .start = s, .len = i - s });
            start = null;
        } else if (start == null) start = i;
    }
    if (start) |s| try parts.append(arena, .{ .start = s, .len = @as(u32, @intCast(lines.len)) - s });
    return .{
        .parts = parts.items,
        .leading = lines.len > 0 and isElision(lines[0]),
        .trailing = lines.len > 0 and isElision(lines[lines.len - 1]),
    };
}

fn isBlank(line: []const u8) bool {
    for (line) |c| if (c != ' ' and c != '\t') return false;
    return true;
}

fn trimIndent(line: []const u8) []const u8 {
    return std.mem.trimStart(u8, line, " \t");
}

/// Q4: a quote's line matches a file line with the indent in front, and an empty line
/// matches any line of only spaces and tabs.
fn lineMatches(q: []const u8, f: []const u8, indent: []const u8) bool {
    if (q.len == 0) return isBlank(f);
    return f.len == indent.len + q.len and std.mem.startsWith(u8, f, indent) and std.mem.endsWith(u8, f, q);
}

fn partAt(lines: []const []const u8, part: Part, file: []const []const u8, at: usize, indent: []const u8) bool {
    if (at + part.len > file.len) return false;
    for (lines[part.start..][0..part.len], file[at..][0..part.len]) |q, f| {
        if (!lineMatches(q, f, indent)) return false;
    }
    return true;
}

/// The indent that `f` has in front of `q`: the spaces and tabs before it, if `f` is
/// them and then `q`.
fn indentFor(q: []const u8, f: []const u8) ?[]const u8 {
    if (f.len < q.len or !std.mem.endsWith(u8, f, q)) return null;
    const indent = f[0 .. f.len - q.len];
    return if (isBlank(indent)) indent else null;
}

/// Where a fresh quote is: its indent, and the file line, counting from 0, where each
/// part starts.
pub const Found = struct { indent: []const u8, starts: []const u32 };

/// Q4: finds the quote in the file. The indent is fixed by the first non-empty line of
/// the first part. The later parts are taken at the first place they match, which finds
/// a match whenever there is one, since a part that matches later could match there too.
pub fn find(arena: Allocator, lines: []const []const u8, file: []const []const u8) !?Found {
    const sh = try shape(arena, lines);
    return findShape(arena, lines, sh, file);
}

fn findShape(arena: Allocator, lines: []const []const u8, sh: Shape, file: []const []const u8) !?Found {
    if (sh.parts.len == 0) return null;
    const first = sh.parts[0];
    const key: ?u32 = for (0..first.len) |k| {
        if (lines[first.start + k].len > 0) break @intCast(k);
    } else null;
    const starts = try arena.alloc(u32, sh.parts.len);
    var s: usize = @intFromBool(sh.leading);
    while (s + first.len <= file.len) : (s += 1) {
        const indent = if (key) |k| indentFor(lines[first.start + k], file[s + k]) orelse continue else "";
        if (!partAt(lines, first, file, s, indent)) continue;
        starts[0] = @intCast(s);
        // An elision always stands between two parts, so at least one line is left out.
        var from = s + first.len + 1;
        const all = for (sh.parts[1..], 1..) |part, n| {
            const at = for (from..file.len) |at| {
                if (partAt(lines, part, file, at, indent)) break at;
            } else break false;
            starts[n] = @intCast(at);
            from = at + part.len + 1;
        } else true;
        if (!all) continue;
        if (sh.trailing and from - 1 >= file.len) continue;
        return .{ .indent = indent, .starts = starts };
    }
    return null;
}

/// What untangle does with a quote (Q5, Q6): nothing, new lines, or a report.
pub const Outcome = union(enum) {
    fresh: Found,
    /// The quote's new lines, elisions included.
    refreshed: []const []const u8,
    problem: []const u8,
};

/// Q5, Q6: the quote's lines as the file has them now, or why that cannot be known.
pub fn refresh(arena: Allocator, lines: []const []const u8, file: []const []const u8) !Outcome {
    const sh = try shape(arena, lines);
    if (sh.parts.len == 0) return .{ .problem = "the quote has no lines to look for" };
    if (try findShape(arena, lines, sh, file)) |found| return .{ .fresh = found };

    // The anchors of the whole quote, in an order the file keeps, fix its indent.
    const lead: usize = @intFromBool(sh.leading);
    const anchors = try longestRun(arena, try anchorsOf(arena, lines, file, lead));
    if (anchors.len == 0) return .{ .problem = "none of the quote's lines is still in the file once" };
    const indent = indentFor(lines[anchors[0].q], file[anchors[0].f]) orelse return .{ .problem = "the file's lines lost the indent the quote leaves out" };

    // First the parts that have anchors, in order, each after the one before.
    const spans = try arena.alloc(?Span, sh.parts.len);
    @memset(spans, null);
    var kept: usize = 0;
    var from = lead;
    var a: usize = 0;
    for (sh.parts, spans) |part, *span| {
        const first = a;
        while (a < anchors.len and anchors[a].q < part.start + part.len) a += 1;
        if (a == first) continue;
        const own = try arena.alloc(Anchor, a - first);
        for (anchors[first..a], own) |anchor, *o| o.* = .{ .q = anchor.q - part.start, .f = anchor.f };
        switch (try place(arena, lines[part.start..][0..part.len], file, from, own, indent)) {
            .span => |placed| {
                span.* = placed.span;
                kept += placed.kept;
                from = placed.span.end + 1;
            },
            .problem => |problem| return .{ .problem = problem },
        }
    }
    // Then the parts without, each in the gap its neighbours leave, where it is most like
    // the file: next to the part before it, or for the first part, next to the part after.
    for (sh.parts, spans, 0..) |part, *span, k| {
        if (span.* != null) continue;
        const lo = if (k == 0) lead else spans[k - 1].?.end + 1;
        const next_start = for (spans[k + 1 ..]) |later| {
            if (later) |l| break l.start;
        } else file.len + @intFromBool(!sh.trailing);
        const hi = next_start -| 1; // an elision stands between, so one line is left out
        const placed = slide(lines[part.start..][0..part.len], file, lo, hi, indent, k == 0) orelse
            return .{ .problem = "a part of the quote with no line of its own left in the file is no longer like any lines there" };
        span.* = placed.span;
        kept += placed.kept;
    }
    // Q6: the parts must come in order, apart, and half the quote must still be there.
    for (spans[1..], spans[0 .. spans.len - 1]) |later, earlier| {
        if (later.?.start < earlier.?.end + 1) return .{ .problem = "two parts of the quote would overlap or come out of order" };
    }
    if (sh.trailing and spans[spans.len - 1].?.end >= file.len) return .{ .problem = "the quote ends with an elision, and nothing is left after its last part" };
    var all: usize = 0;
    for (lines) |line| if (line.len > 0 and !isElision(line)) {
        all += 1;
    };
    if (kept * 2 < all) return .{ .problem = "fewer than half of the quote's lines are still in the file" };

    var new: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    for (sh.parts, spans) |part, span| {
        while (at < part.start) : (at += 1) try new.append(arena, lines[at]);
        for (file[span.?.start..span.?.end], span.?.start..) |f, n| {
            if (isBlank(f)) {
                try new.append(arena, "");
                continue;
            }
            if (!std.mem.startsWith(u8, f, indent)) {
                return .{ .problem = try std.fmt.allocPrint(arena, "line {d} of the file does not start with the quote's indent", .{n + 1}) };
            }
            const line = f[indent.len..];
            if (isElision(line)) {
                return .{ .problem = try std.fmt.allocPrint(arena, "line {d} of the file would read as an elision", .{n + 1}) };
            }
            try new.append(arena, line);
        }
        at = part.start + part.len;
    }
    while (at < lines.len) : (at += 1) try new.append(arena, lines[at]);
    return .{ .refreshed = new.items };
}

const Span = struct { start: usize, end: usize };
/// A part's place in the file, and how many of its non-empty lines are there unchanged.
const Place = struct { span: Span, kept: usize };
const Placed = union(enum) { span: Place, problem: []const u8 };

/// A line of the quote that occurs once in it and once in the file, by its index in the
/// quote (or in a part) and in the file.
const Anchor = struct { q: u32, f: u32 };

/// Q5: places a part that has anchors in the file, after `from`. Its anchors pick the
/// place, the line diff aligns it there, and its first and last lines say where it now
/// starts and ends.
fn place(arena: Allocator, part: []const []const u8, file: []const []const u8, from: usize, anchors: []const Anchor, indent: []const u8) !Placed {
    // The window reaches as far beyond the outer anchors as the part does, twice over,
    // so that lines added at its edges are still in it.
    const head = anchors[0].q;
    const tail: u32 = @as(u32, @intCast(part.len)) - 1 - anchors[anchors.len - 1].q;
    const w_start = @max(from, anchors[0].f -| (2 * head + 2));
    const w_end = @min(file.len, anchors[anchors.len - 1].f + 2 * tail + 3);
    if (anchors[0].f < from) return .{ .problem = "two parts of the quote would overlap or come out of order" };

    const base = try arena.alloc([]const u8, part.len);
    for (part, base) |q, *b| b.* = if (q.len == 0) "" else try std.mem.concat(arena, u8, &.{ indent, q });
    const window = try arena.alloc([]const u8, w_end - w_start);
    for (file[w_start..w_end], window) |f, *w| w.* = if (isBlank(f)) "" else f;
    const hunks = try diff.diff(arena, base, window);
    var kept: usize = 0;
    for (base, 0..) |b, i| {
        if (b.len > 0 and !inHunk(hunks, @intCast(i))) kept += 1;
    }

    // The edges are found from the anchors next to them: the lines before the first anchor
    // are diffed with the window's lines before it, and the lines after the last with the
    // lines after it. The diff trims what is equal next to the anchor first, so an edge
    // that is a common line, such as a closing brace, is taken nearest the anchor.
    const first_anchor = anchors[0].f - w_start;
    const last_anchor = anchors[anchors.len - 1].f - w_start;
    const first = if (head == 0) first_anchor else blk: {
        const h = try diff.diff(arena, base[0..head], window[0..first_anchor]);
        break :blk boundary(h, 0, base[0..head], window[0..first_anchor], true) orelse return .{ .problem = "the first line of a part is no longer in the file" };
    };
    const last = if (tail == 0) last_anchor else blk: {
        const from_q = anchors[anchors.len - 1].q + 1;
        const after = window[last_anchor + 1 ..];
        const h = try diff.diff(arena, base[from_q..], after);
        const j = boundary(h, tail - 1, base[from_q..], after, false) orelse return .{ .problem = "the last line of a part is no longer in the file" };
        break :blk last_anchor + 1 + j;
    };
    if (last < first) return .{ .problem = "a part's first and last lines changed places" };
    return .{ .span = .{ .span = .{ .start = w_start + first, .end = w_start + last + 1 }, .kept = kept } };
}

/// Q5: places a part that has no anchor at the lines between `lo` and `hi` where every one
/// of its lines is the file's line or like it, with as many the same as can be. Ties go
/// nearest `lo`, or nearest `hi` when `toward_hi`. The part keeps its number of lines.
fn slide(part: []const []const u8, file: []const []const u8, lo: usize, hi: usize, indent: []const u8, toward_hi: bool) ?Place {
    if (hi < lo or hi - lo < part.len) return null;
    var best: ?Place = null;
    var s = lo;
    while (s + part.len <= hi) : (s += 1) {
        var kept: usize = 0;
        const fits = for (part, file[s..][0..part.len]) |q, f| {
            if (lineMatches(q, f, indent)) {
                if (q.len > 0) kept += 1;
            } else if (q.len == 0 or !similar(q, f)) break false;
        } else true;
        if (!fits) continue;
        if (best == null or kept > best.?.kept or (kept == best.?.kept and toward_hi)) {
            best = .{ .span = .{ .start = s, .end = s + part.len }, .kept = kept };
        }
    }
    return best;
}

fn inHunk(hunks: []const diff.Hunk, i: u32) bool {
    for (hunks) |h| if (i >= h.a and i < h.a_end) return true;
    return false;
}

/// The window line that the part's line `i` became: the same line, or in a hunk the
/// changed line most like it, nearest the part's middle. Null if it became no line.
fn boundary(hunks: []const diff.Hunk, i: u32, base: []const []const u8, window: []const []const u8, first: bool) ?u32 {
    var delta: i64 = 0;
    for (hunks) |h| {
        if (i < h.a) break;
        if (i < h.a_end) {
            if (first) {
                var j = h.b_end;
                while (j > h.b) {
                    j -= 1;
                    if (similar(base[i], window[j])) return j;
                }
            } else {
                for (h.b..h.b_end) |j| if (similar(base[i], window[j])) return @intCast(j);
            }
            return null;
        }
        delta = @as(i64, h.b_end) - @as(i64, h.a_end);
    }
    return @intCast(@as(i64, i) + delta);
}

/// Whether a changed line is still recognisably the line it replaced: half of the
/// shorter one is a common start or a common end.
fn similar(a: []const u8, b: []const u8) bool {
    const x = trimIndent(a);
    const y = trimIndent(b);
    const shorter = @min(x.len, y.len);
    if (shorter == 0) return x.len == y.len;
    var prefix: usize = 0;
    while (prefix < shorter and x[prefix] == y[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < shorter and x[x.len - 1 - suffix] == y[y.len - 1 - suffix]) suffix += 1;
    return prefix * 2 >= shorter or suffix * 2 >= shorter;
}

fn anchorsOf(arena: Allocator, lines: []const []const u8, file: []const []const u8, from: usize) ![]const Anchor {
    const Count = struct { n: u32, at: u32 };
    var in_quote: std.StringHashMapUnmanaged(Count) = .empty;
    for (lines, 0..) |q, i| {
        const key = trimIndent(q);
        if (key.len == 0 or isElision(q)) continue;
        const slot = try in_quote.getOrPut(arena, key);
        if (slot.found_existing) slot.value_ptr.n += 1 else slot.value_ptr.* = .{ .n = 1, .at = @intCast(i) };
    }
    var in_file: std.StringHashMapUnmanaged(Count) = .empty;
    for (file[@min(from, file.len)..], from..) |f, n| {
        const key = trimIndent(f);
        if (!in_quote.contains(key)) continue;
        const slot = try in_file.getOrPut(arena, key);
        if (slot.found_existing) slot.value_ptr.n += 1 else slot.value_ptr.* = .{ .n = 1, .at = @intCast(n) };
    }
    var anchors: std.ArrayList(Anchor) = .empty;
    for (lines, 0..) |q, i| {
        const key = trimIndent(q);
        if (key.len == 0 or isElision(q)) continue;
        const p = in_quote.get(key).?;
        const f = in_file.get(key) orelse continue;
        if (p.n == 1 and f.n == 1) try anchors.append(arena, .{ .q = @intCast(i), .f = f.at });
    }
    return anchors.items;
}

/// The longest run of anchors that comes in the same order in the part and in the file,
/// as patience diff takes it. The anchors are in the part's order.
fn longestRun(arena: Allocator, anchors: []const Anchor) ![]const Anchor {
    if (anchors.len == 0) return anchors;
    // tails[k]: the anchor that ends the best run of length k + 1 found so far.
    const tails = try arena.alloc(u32, anchors.len);
    const before = try arena.alloc(?u32, anchors.len);
    var len: usize = 0;
    for (anchors, 0..) |a, i| {
        var lo: usize = 0;
        var hi: usize = len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (anchors[tails[mid]].f < a.f) lo = mid + 1 else hi = mid;
        }
        before[i] = if (lo > 0) tails[lo - 1] else null;
        tails[lo] = @intCast(i);
        if (lo == len) len += 1;
    }
    const run = try arena.alloc(Anchor, len);
    var at: ?u32 = tails[len - 1];
    var k = len;
    while (at) |i| {
        k -= 1;
        run[k] = anchors[i];
        at = before[i];
    }
    return run;
}

/// The edits that give the quote its new lines. The block's closing delimiter stays.
pub fn edits(arena: Allocator, quote: Quote, new: []const []const u8) ![]const untangle.Edit {
    var list: std.ArrayList(untangle.Edit) = .empty;
    const old = quote.lines;
    const both = @min(old.len, new.len);
    for (0..both) |i| {
        if (std.mem.eql(u8, old[i], new[i])) continue;
        try list.append(arena, .{ .doc = quote.doc, .line = quote.first_line + @as(u32, @intCast(i)), .kind = .replace, .text = new[i] });
    }
    for (both..old.len) |i| {
        try list.append(arena, .{ .doc = quote.doc, .line = quote.first_line + @as(u32, @intCast(i)), .kind = .delete });
    }
    const close = quote.first_line + @as(u32, @intCast(old.len));
    for (new[both..]) |line| try list.append(arena, .{ .doc = quote.doc, .line = close, .kind = .insert, .text = line });
    return list.items;
}

/// Like U9, for quotes: the edited documents, read again, must hold every quote fresh. A
/// new line that closes the block, or reads as a label, shows up here. `files` holds the
/// text of every quoted file. Returns null, or a message for the first quote that is not.
pub fn verify(arena: Allocator, docs: []const types.Document, roots: []const []const u8, files: []const untangle.FileText) !?[]const u8 {
    const texts = try arena.alloc([]const u8, docs.len);
    for (docs, texts) |doc, *text| text.* = try untangle.render(arena, doc);
    var fs: untangle.MemoryFs = .{ .docs = docs, .texts = texts };
    var diags = types.Diagnostics.init(arena);
    const set = try @import("docset.zig").load(arena, &fs, roots, &diags);
    for (diags.list.items) |d| {
        if (std.mem.startsWith(u8, d.message, "C12:")) continue;
        return try std.fmt.allocPrint(arena, "the edited documents have errors: {s}:{d}: {s}", .{ set.docs[d.doc].path, d.line, d.message });
    }
    for (set.quotes) |q| {
        const text = for (files) |f| {
            if (std.mem.eql(u8, f.path, q.path)) break f.text;
        } else continue;
        if (try find(arena, q.lines, try scan.splitLines(arena, text)) == null) {
            return try std.fmt.allocPrint(arena, "{s}:{d}: the edited quote of {s} does not read back as written", .{ set.docs[q.doc].path, q.line, q.path });
        }
    }
    return null;
}

// Tests ----------------------------------------------------------------------

const t = std.testing;

fn split(a: Allocator, text: []const u8) ![]const []const u8 {
    return scan.splitLines(a, text);
}

fn expectLines(want: []const u8, got: []const []const u8) !void {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const joined = try std.mem.join(a.allocator(), "\n", got);
    try t.expectEqualStrings(want, joined);
}

const world =
    \\const std = @import("std");
    \\
    \\pub const World = struct {
    \\    ids: Ids,
    \\
    \\    pub fn spawn(self: *World, kind: Kind) !Entity {
    \\        const id = try self.ids.next();
    \\        try self.add(id, kind);
    \\        return .{ .id = id };
    \\    }
    \\
    \\    pub fn despawn(self: *World, e: Entity) void {
    \\        self.ids.free(e.id);
    \\    }
    \\};
    \\
;

test "Q4: a quote matches with its indent left out, and empty lines match blank ones" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const file = try split(a, world);
    const found = (try find(a, try split(a, "pub fn spawn(self: *World, kind: Kind) !Entity {\n    const id = try self.ids.next();"), file)).?;
    try t.expectEqualStrings("    ", found.indent);
    try t.expectEqual(5, found.starts[0]);
    // With its own indent kept, too.
    const kept = (try find(a, try split(a, "    pub fn despawn(self: *World, e: Entity) void {"), file)).?;
    try t.expectEqualStrings("", kept.indent);
    // The empty line of the quote matches the file's empty line.
    try t.expect(try find(a, try split(a, "}\n\npub fn despawn(self: *World, e: Entity) void {"), file) != null);
    // A line that is not there.
    try t.expect(try find(a, try split(a, "pub fn spawn(self: *World) !Entity {"), file) == null);
    // A line with something else in front of it is not indented.
    try t.expect(try find(a, try split(a, "World, kind: Kind) !Entity {"), file) == null);
}

test "Q3, Q4: elisions leave out lines, at least one, and parts come in order" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const file = try split(a, world);
    const q = try split(a, "pub fn spawn(self: *World, kind: Kind) !Entity {\n    … the work\n    return .{ .id = id };\n}");
    const found = (try find(a, q, file)).?;
    try t.expectEqual(2, found.starts.len);
    try t.expectEqual(5, found.starts[0]);
    try t.expectEqual(8, found.starts[1]);
    // An elision must leave out a line.
    try t.expect(try find(a, try split(a, "const id = try self.ids.next();\n… nothing\ntry self.add(id, kind);"), file) == null);
    // Parts out of order do not match.
    try t.expect(try find(a, try split(a, "self.ids.free(e.id);\n…\nconst id = try self.ids.next();"), file) == null);
    // An elision first or last needs a line there.
    try t.expect(try find(a, try split(a, "…\nconst std = @import(\"std\");"), file) == null);
    try t.expect(try find(a, try split(a, "…\npub const World = struct {"), file) != null);
    try t.expect(try find(a, try split(a, "self.ids.free(e.id);\n…"), file) != null);
    // The file ends at "};", so an elision after it stands for nothing.
    try t.expect(try find(a, try split(a, "};\n…"), file) == null);
    const sh = try shape(a, try split(a, "…\n…\nx\n…"));
    try t.expectEqual(1, sh.parts.len);
    try t.expect(sh.leading and sh.trailing);
}

test "Q5: a quote follows lines added, changed and removed inside it" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const quote = try split(a, "pub fn spawn(self: *World, kind: Kind) !Entity {\n    const id = try self.ids.next();\n    try self.add(id, kind);\n    return .{ .id = id };\n}");
    const now = try split(a,
        \\pub const World = struct {
        \\    pub fn spawn(self: *World, kind: Kind, at: Vec) !Entity {
        \\        const id = try self.ids.next();
        \\        self.log("spawn");
        \\        try self.add(id, kind);
        \\        return .{ .id = id };
        \\    }
        \\
        \\    pub fn despawn(self: *World, e: Entity) void {
        \\    }
        \\};
    );
    const out = try refresh(a, quote, now);
    try expectLines(
        \\pub fn spawn(self: *World, kind: Kind, at: Vec) !Entity {
        \\    const id = try self.ids.next();
        \\    self.log("spawn");
        \\    try self.add(id, kind);
        \\    return .{ .id = id };
        \\}
    , out.refreshed);
    // A fresh quote is left as it is.
    const again = try refresh(a, out.refreshed, now);
    try t.expect(again == .fresh);
}

test "Q5: parts are refreshed one by one, and the elisions stay" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const quote = try split(a, "fn run() void {\n    setup();\n    … the loop\n    teardown();\n}");
    const now = try split(a, "fn run() void {\n    setup();\n    prepare();\n    while (go()) step();\n    teardown(true);\n}");
    const out = try refresh(a, quote, now);
    // The first part is still there as it was, so the new lines fall to the elision.
    try expectLines("fn run() void {\n    setup();\n    … the loop\n    teardown(true);\n}", out.refreshed);
}

test "Q6: a rewritten quote, a lost first line, and a line that would read as an elision are reported" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const quote = try split(a, "fn a() void {\n    one();\n    two();\n    three();\n}");
    const rewritten = try refresh(a, quote, try split(a, "fn b() u8 {\n    return 1;\n}"));
    try t.expect(rewritten == .problem);
    // The first line was removed: the line before it is not like it.
    const lost = try refresh(a, quote, try split(a, "const x = 1;\n    one();\n    two();\n    three();\n    four();\n}"));
    try t.expect(lost == .problem);
    try t.expect(std.mem.indexOf(u8, lost.problem, "first line") != null);
    const ellipsis = try refresh(a, quote, try split(a, "fn a() void {\n    one();\n    \u{2026} two\n    three();\n}"));
    try t.expect(ellipsis == .problem);
    try t.expect(std.mem.indexOf(u8, ellipsis.problem, "elision") != null);
    try t.expect((try refresh(a, try split(a, "…"), quote)) == .problem);
}

test "Q5: the edits that give a quote its new lines" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const lines = try split(a, "a\nb\nc");
    const quote: Quote = .{ .doc = 0, .line = 1, .written = "x", .path = "x", .first_line = 3, .lines = lines };
    const longer = try edits(a, quote, try split(a, "a\nB\nc\nd"));
    try t.expectEqual(2, longer.len);
    try t.expectEqual(.replace, longer[0].kind);
    try t.expectEqual(4, longer[0].line);
    try t.expectEqual(.insert, longer[1].kind);
    try t.expectEqual(6, longer[1].line);
    const shorter = try edits(a, quote, try split(a, "a"));
    try t.expectEqual(2, shorter.len);
    try t.expectEqual(.delete, shorter[0].kind);
    try t.expectEqual(4, shorter[0].line);
}
