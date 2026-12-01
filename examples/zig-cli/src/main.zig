//! wordfreq: counts the words in files, or in stdin, and prints the most
//! common ones. --sample counts a short poem built into the program.
//!
//!   wordfreq [-n N] [--sample] [FILE...]

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const usage = "usage: wordfreq [-n N] [--sample] [FILE...]\n";

/// Carl Sandburg's "Fog" (1916), for --sample: Railpack's deploy keeps only
/// zig-out/bin, so the text is in the binary rather than beside it.
const sample = @embedFile("poem.txt");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buf: [4096]u8 = undefined;
    var out_w: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};

    var top: usize = 10;
    var use_sample = false;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(gpa);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            try out.writeAll(usage);
            return;
        } else if (std.mem.eql(u8, a, "--sample")) {
            use_sample = true;
        } else if (std.mem.eql(u8, a, "-n")) {
            i += 1;
            if (i == args.len) return fail(io, "-n needs a number\n");
            top = std.fmt.parseInt(usize, args[i], 10) catch return fail(io, "-n needs a number\n");
        } else try files.append(gpa, a);
    }

    var counts: Counts = .{};
    defer counts.deinit(gpa);
    if (use_sample) {
        try counts.add(gpa, sample);
    } else if (files.items.len == 0) {
        var in_buf: [4096]u8 = undefined;
        var in_r: Io.File.Reader = .init(.stdin(), io, &in_buf);
        const text = try in_r.interface.allocRemaining(gpa, .limited(256 << 20));
        defer gpa.free(text);
        try counts.add(gpa, text);
    } else for (files.items) |f| {
        const text = Io.Dir.cwd().readFileAlloc(io, f, gpa, .limited(256 << 20)) catch |err| {
            var buf: [512]u8 = undefined;
            return fail(io, std.fmt.bufPrint(&buf, "wordfreq: {s}: {t}\n", .{ f, err }) catch "wordfreq: can't read a file\n");
        };
        defer gpa.free(text);
        try counts.add(gpa, text);
    }

    try out.print("Hello from Zig {s}: {d} words, {d} distinct\n", .{ builtin.zig_version_string, counts.total, counts.map.count() });
    const ranked = try counts.ranked(gpa);
    defer gpa.free(ranked);
    for (ranked[0..@min(top, ranked.len)]) |e| try out.print("{d:>7}  {s}\n", .{ e.n, e.word });
}

fn fail(io: Io, msg: []const u8) !void {
    var w: Io.File.Writer = .init(.stderr(), io, &.{});
    try w.interface.writeAll(msg);
    std.process.exit(1);
}

/// Words, lowercased, with how often each was seen.
const Counts = struct {
    map: std.StringHashMapUnmanaged(usize) = .empty,
    total: usize = 0,

    const Entry = struct { word: []const u8, n: usize };

    fn deinit(c: *Counts, gpa: std.mem.Allocator) void {
        var it = c.map.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        c.map.deinit(gpa);
    }

    /// Counts each run of letters, digits, and apostrophes in `text`.
    fn add(c: *Counts, gpa: std.mem.Allocator, text: []const u8) !void {
        var word: std.ArrayList(u8) = .empty;
        defer word.deinit(gpa);
        for (text, 0..) |ch, j| {
            if (std.ascii.isAlphanumeric(ch) or ch == '\'') try word.append(gpa, std.ascii.toLower(ch));
            if (word.items.len > 0 and (j + 1 == text.len or !(std.ascii.isAlphanumeric(text[j + 1]) or text[j + 1] == '\''))) {
                const w = std.mem.trim(u8, word.items, "'");
                if (w.len > 0) {
                    const gop = try c.map.getOrPut(gpa, w);
                    if (!gop.found_existing) {
                        gop.key_ptr.* = try gpa.dupe(u8, w);
                        gop.value_ptr.* = 0;
                    }
                    gop.value_ptr.* += 1;
                    c.total += 1;
                }
                word.clearRetainingCapacity();
            }
        }
    }

    /// Every word, the most common first, ties in alphabetical order.
    fn ranked(c: *const Counts, gpa: std.mem.Allocator) ![]Entry {
        const list = try gpa.alloc(Entry, c.map.count());
        var it = c.map.iterator();
        var k: usize = 0;
        while (it.next()) |e| : (k += 1) list[k] = .{ .word = e.key_ptr.*, .n = e.value_ptr.* };
        std.mem.sort(Entry, list, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.n > b.n or (a.n == b.n and std.mem.lessThan(u8, a.word, b.word));
            }
        }.lt);
        return list;
    }
};

test "counts words case-insensitively and ranks them" {
    const gpa = std.testing.allocator;
    var c: Counts = .{};
    defer c.deinit(gpa);
    try c.add(gpa, "The cat and the hat. THE end, isn't it?");
    try std.testing.expectEqual(@as(usize, 9), c.total);
    const r = try c.ranked(gpa);
    defer gpa.free(r);
    try std.testing.expectEqualStrings("the", r[0].word);
    try std.testing.expectEqual(@as(usize, 3), r[0].n);
    try std.testing.expectEqualStrings("and", r[1].word);
    try std.testing.expect(c.map.contains("isn't"));
}
