//! Starting h9 machines (design/prototype.md, "One program, two binaries"):
//! the one place h9x calls `h9.Machine`, so every machine gets the same
//! host settings.
//!
//! `Host` is what machines take from the host environment, read once per
//! process: the proxy, the host's CA roots, DNS servers, the socket
//! directory, and the engine (`H9X_BACKEND`). `options` adds those to a machine's
//! options, and `run` starts a machine, runs one program, and ends it.
//!
//! Policy is compiled into `h9.Machine.Options` by policy.zig; this file
//! takes options as they are.

const std = @import("std");
const h9 = @import("h9");
const builtin = @import("builtin");

pub const Options = h9.Machine.Options;
pub const Stdio = h9.Machine.Stdio;
pub const Status = h9.Status;

/// Where the guest finds its CA bundle (design/host-ca.md): the root's own
/// roots with the host's added. The roots have `/h9x` for the guest
/// scripts' trees, and `ca` is a member rooted under it.
pub const guest_ca_dir = "/h9x/ca";
pub const guest_ca_file = guest_ca_dir ++ "/ca.pem";
/// Where the roots keep the system's CA bundle. The same bundle is mounted
/// over it read-only, for programs that ignore `SSL_CERT_FILE` or are
/// started without it: Railpack runs mise with an environment of its own,
/// so behind a TLS-intercepting proxy mise couldn't resolve a version,
/// and Railpack wrote a plan with no steps. A bind, it never lands in a
/// layer.
pub const system_ca_dir = "/etc/ssl/certs";
/// The bundle's names in the bundle directory: ca.pem for the variables,
/// and the names the roots' own bundle has (Wolfi's and Alpine's
/// /etc/ssl/certs), for `system_ca_dir`.
const ca_names = [_][]const u8{ "ca.pem", "ca-certificates.crt", "ca-bundle.crt" };
/// Where a root keeps its own bundle, relative to a layer.
const root_bundles = [_][]const u8{ "etc/ssl/certs/ca-certificates.crt", "etc/ssl/certs/ca-bundle.crt" };

pub const Host = struct {
    /// For connections h9 makes itself.
    proxy: h9.Machine.Proxy = .{},
    /// HTTPS_PROXY, passed into the guest.
    https_proxy: ?[]const u8 = null,
    /// The host's CA roots as PEM: the certificates in `SSL_CERT_FILE`
    /// when it's set, or else the host's trust store (the macOS keychains,
    /// Windows's ROOT store, or the Linux system bundle). Null when there
    /// are none.
    ca_pem: ?[]const u8 = null,
    /// Where bundles are kept for machines to mount: `STATE/ca`.
    ca_cache: []const u8 = "",
    /// A bundle directory holding only `ca_pem`, for a machine whose
    /// root's bundle can't be merged with it.
    ca_dir: ?[]const u8 = null,
    nameservers: []const []const u8 = &.{},
    tmp_dir: []const u8 = h9.Machine.default_tmp_dir,
    /// h9's engine for every machine (h9's `--engine`).
    engine: h9.engine.Choice = .auto,

    pub const InitError = error{ BadBackend, CaUnreadable, OutOfMemory };

    /// Reads the host's settings. `state_dir` is where CA bundles are
    /// kept (the cache), so the guest never sees the directory they came
    /// from.
    pub fn init(
        arena: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        state_dir: []const u8,
    ) InitError!Host {
        var h: Host = .{};
        h.proxy = .{
            .http = env.get("HTTP_PROXY") orelse env.get("http_proxy"),
            .https = env.get("HTTPS_PROXY") orelse env.get("https_proxy"),
            .no_proxy = env.get("NO_PROXY") orelse env.get("no_proxy") orelse "",
        };
        h.https_proxy = h.proxy.https;
        h.tmp_dir = env.get("TMPDIR") orelse h9.Machine.default_tmp_dir;
        if (env.get("H9X_BACKEND")) |b| {
            h.engine = std.meta.stringToEnum(h9.engine.Choice, b) orelse return error.BadBackend;
        }
        h.nameservers = try hostNameservers(arena, io);
        h.ca_pem = if (env.get("SSL_CERT_FILE")) |f| if (f.len > 0) p: {
            const text = std.Io.Dir.cwd().readFileAlloc(io, f, arena, .limited(16 << 20)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.CaUnreadable,
            };
            break :p try normalizePem(arena, text);
        } else try hostRoots(arena, io) else try hostRoots(arena, io);
        if (h.ca_pem) |pem| {
            h.ca_cache = try std.fs.path.join(arena, &.{ state_dir, "ca" });
            h.ca_dir = writeBundle(arena, io, h.ca_cache, pem, pem) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.CaUnreadable,
            };
        }
        return h;
    }

    /// `opts` with the host's settings added: the proxy and CA variables in
    /// the guest's environment, the CA bundle's mounts, the DNS servers,
    /// the socket directory, and the engine. The caller's env and mounts
    /// come first. The CA bundle is the root's own, read from `opts`'s
    /// root layers, with the host's roots added.
    pub fn options(h: Host, arena: std.mem.Allocator, io: std.Io, opts: Options) error{OutOfMemory}!Options {
        var o = opts;
        o.engine = h.engine;
        o.proxy = h.proxy;
        o.tmp_dir = h.tmp_dir;
        if (o.nameservers.len == 0) o.nameservers = h.nameservers;

        var env: std.ArrayList(h9.EnvVar) = .empty;
        try env.appendSlice(arena, opts.env);
        if (h.https_proxy) |p| {
            try env.append(arena, .{ .name = "HTTPS_PROXY", .value = p });
            try env.append(arena, .{ .name = "https_proxy", .value = p });
            // Node's fetch (corepack's downloads, Deno's npm) ignores the
            // proxy variables unless asked, and goes direct, which a
            // sandbox allowing only the proxy refuses.
            try env.append(arena, .{ .name = "NODE_USE_ENV_PROXY", .value = "1" });
        }
        var mounts: std.ArrayList(h9.Machine.Mount) = .empty;
        for (opts.mounts) |m| {
            var k = m;
            if (k.kind == .dir) k.src = try kernPath(arena, k.src);
            try mounts.append(arena, k);
        }
        if (try h.bundleDir(arena, io, opts.mounts)) |host_d| {
            const d = try kernPath(arena, host_d);
            try mounts.append(arena, .{ .kind = .dir, .src = d, .dst = "#L" ++ guest_ca_dir, .access = .ro });
            try mounts.append(arena, .{ .kind = .dir, .src = d, .dst = "#L" ++ system_ca_dir, .access = .ro });
            for ([_][]const u8{ "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "GIT_SSL_CAINFO" }) |n|
                try env.append(arena, .{ .name = n, .value = guest_ca_file });
        }
        o.env = env.items;
        o.mounts = mounts.items;
        if (o.cwd) |c| o.cwd = try kernPath(arena, c);
        return o;
    }

    /// The bundle directory for a machine with `mounts`: every bundle the
    /// root's layers (the dir mounts at `#L`) have, with the host's roots
    /// added, so a host bundle holding only a proxy's root doesn't take
    /// the public roots away. It falls back to the host's roots alone if
    /// the merged bundle can't be written, and is null with no host roots.
    fn bundleDir(h: Host, arena: std.mem.Allocator, io: std.Io, mounts: []const h9.Machine.Mount) error{OutOfMemory}!?[]const u8 {
        const host_pem = h.ca_pem orelse return null;
        var root: std.ArrayList(u8) = .empty;
        for (mounts) |m| {
            if (m.kind != .dir or !std.mem.eql(u8, m.dst, "#L")) continue;
            for (root_bundles) |name| {
                const text = readBeneath(arena, io, m.src, name) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                try root.appendSlice(arena, text);
                try root.append(arena, '\n');
            }
        }
        if (root.items.len == 0) return h.ca_dir;
        var b: Merge = .{};
        try b.addPem(arena, root.items);
        try b.addPem(arena, host_pem);
        return writeBundle(arena, io, h.ca_cache, b.out.items, try std.mem.concat(arena, u8, &.{ root.items, host_pem })) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => h.ca_dir,
        };
    }
};

/// A file in a root layer, read without following a symlink out of it: a
/// layer an untrusted build wrote could point its bundle at any host file.
fn readBeneath(arena: std.mem.Allocator, io: std.Io, layer: []const u8, name: []const u8) ![]const u8 {
    var d = try std.Io.Dir.cwd().openDir(io, layer, .{});
    defer d.close(io);
    var f = try d.openFile(io, name, .{ .follow_symlinks = false, .resolve_beneath = true });
    defer f.close(io);
    var buf: [64 << 10]u8 = undefined;
    var r = f.reader(io, &buf);
    return r.interface.allocRemaining(arena, .limited(16 << 20));
}

/// A CA bundle being built: PEM certificates, each once.
const Merge = struct {
    out: std.ArrayList(u8) = .empty,
    seen: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    count: usize = 0,

    /// Adds the certificates in `pem`, skipping any it has and any that
    /// don't decode. Anything else in the text is dropped.
    fn addPem(b: *Merge, arena: std.mem.Allocator, pem: []const u8) error{OutOfMemory}!void {
        const begin = "-----BEGIN CERTIFICATE-----";
        const end = "-----END CERTIFICATE-----";
        const dec = std.base64.standard.decoderWithIgnore(" \t\r\n");
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, pem, i, begin)) |s| {
            const body = s + begin.len;
            const e = std.mem.indexOfPos(u8, pem, body, end) orelse break;
            i = e + end.len;
            const enc = pem[body..e];
            const buf = try arena.alloc(u8, enc.len / 4 * 3 + 3);
            const n = dec.decode(buf, enc) catch continue;
            try b.addDer(arena, buf[0..n]);
        }
    }

    /// Adds one DER certificate, as PEM, unless it has it.
    fn addDer(b: *Merge, arena: std.mem.Allocator, der: []const u8) error{OutOfMemory}!void {
        if (der.len == 0) return;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(der, &digest, .{});
        if ((try b.seen.getOrPut(arena, digest)).found_existing) return;
        const enc = std.base64.standard.Encoder;
        const text = try arena.alloc(u8, enc.calcSize(der.len));
        _ = enc.encode(text, der);
        try b.out.appendSlice(arena, "-----BEGIN CERTIFICATE-----\n");
        var rest: []const u8 = text;
        while (rest.len > 0) {
            const k = @min(rest.len, 64);
            try b.out.appendSlice(arena, rest[0..k]);
            try b.out.append(arena, '\n');
            rest = rest[k..];
        }
        try b.out.appendSlice(arena, "-----END CERTIFICATE-----\n");
        b.count += 1;
    }
};

/// `text`'s certificates as PEM, or null if it has none.
fn normalizePem(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    var b: Merge = .{};
    try b.addPem(arena, text);
    return if (b.count == 0) null else b.out.items;
}

/// The host trust store's roots as PEM, through std's reader of it: the
/// macOS keychains, Windows's ROOT store, or the system bundle on Linux
/// and the BSDs. Null if it can't be read or is empty. std skips expired
/// roots and ones it can't parse, and keeps one root per subject.
fn hostRoots(arena: std.mem.Allocator, io: std.Io) error{OutOfMemory}!?[]const u8 {
    const Bundle = std.crypto.Certificate.Bundle;
    var bundle: Bundle = .empty;
    bundle.rescan(arena, io, std.Io.Clock.real.now(io)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    // In the order they were read, so the same store makes the same bytes.
    const starts = try arena.alloc(u32, bundle.map.count());
    var it = bundle.map.valueIterator();
    var n: usize = 0;
    while (it.next()) |v| : (n += 1) starts[n] = v.*;
    std.mem.sortUnstable(u32, starts, {}, std.sort.asc(u32));
    var b: Merge = .{};
    for (starts) |s| {
        const el = std.crypto.Certificate.der.Element.parse(bundle.bytes.items, s) catch continue;
        try b.addDer(arena, bundle.bytes.items[s..el.slice.end]);
    }
    return if (b.count == 0) null else b.out.items;
}

/// A host directory as h9 takes one for a dir mount or the cwd: unchanged
/// on POSIX, and `/C:/a/b` for `C:\a\b` on Windows (hyper9's
/// docs/embedding.md, "Rules for embedders", and `kernPath` in its
/// src/main.zig). A path already in that form is left as it is.
pub fn kernPath(arena: std.mem.Allocator, p: []const u8) error{OutOfMemory}![]const u8 {
    if (builtin.os.tag != .windows) return p;
    if (p.len < 2 or p[1] != ':') return p;
    const out = try arena.alloc(u8, p.len + 1);
    out[0] = '/';
    for (p, out[1..]) |c, *o| o.* = if (c == '\\') '/' else c;
    out[1] = std.ascii.toUpper(out[1]);
    // "C:/" is "/C:".
    return if (out.len == 4 and out[3] == '/') out[0..3] else out;
}

test kernPath {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings("/C:/Users/me/x", try kernPath(ar, "c:\\Users\\me/x"));
        try std.testing.expectEqualStrings("/C:", try kernPath(ar, "C:\\"));
        try std.testing.expectEqualStrings("/C:/a", try kernPath(ar, "/C:/a"));
    } else {
        try std.testing.expectEqualStrings("/home/me", try kernPath(ar, "/home/me"));
    }
}

/// h9 doesn't export `Machine.run`'s error set by name, so it's taken from
/// the function.
const MachineRunError = @typeInfo(@typeInfo(@TypeOf(h9.Machine.run)).@"fn".return_type.?).error_union.error_set;

pub const RunError = h9.Machine.InitError || MachineRunError || error{OutOfMemory};

/// Starts a machine with `opts` and the host's settings, runs `argv` (a
/// guest path or name first), and ends the machine. On a setup failure,
/// `why` says what h9 said, for exit 125.
pub fn run(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    host: Host,
    opts: Options,
    argv: []const []const u8,
    why: *[]const u8,
) RunError!Status {
    std.debug.assert(argv.len > 0);
    why.* = "";
    var m = try h9.Machine.init(gpa, io, try host.options(arena, io, opts));
    defer m.deinit();
    return m.run(.{ .guest = argv[0] }, argv) catch |e| {
        why.* = try arena.dupe(u8, if (m.err_msg.len > 0) m.err_msg else @errorName(e));
        return e;
    };
}

/// The exit code for a program's status, as h9 maps it: an empty status
/// is 0, a number is itself, anything else is 1, and a timeout is 124.
pub fn exitCode(status: Status) u8 {
    switch (status) {
        .exited => |msg| {
            if (msg.len == 0) return 0;
            if (msg.len <= 3 and msg[0] != '0') {
                if (std.fmt.parseInt(u8, msg, 10)) |n| return n else |_| {}
            }
            return 1;
        },
        .killed => |msg| {
            if (std.mem.eql(u8, msg, "h9: timeout")) return 124;
            return 125;
        },
    }
}

/// Writes `pem` into `CACHE/SHA/` under each of `ca_names`, keyed by
/// `key` (what `pem` was made from, so a bundle already written isn't
/// merged again), and returns the directory. Each file is written beside
/// its name and renamed into place, so a machine starting at the same
/// time never mounts half a bundle.
fn writeBundle(arena: std.mem.Allocator, io: std.Io, cache_dir: []const u8, pem: []const u8, key: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    const dir = try std.fs.path.join(arena, &.{ cache_dir, &hex });
    if (cwd.access(io, try std.fs.path.join(arena, &.{ dir, ca_names[ca_names.len - 1] }), .{})) |_| return dir else |_| {}
    try cwd.createDirPath(io, dir);
    var rand: [8]u8 = undefined;
    io.random(&rand);
    for (ca_names) |name| {
        const dst = try std.fs.path.join(arena, &.{ dir, name });
        const tmp = try std.fmt.allocPrint(arena, "{s}.{x}.tmp", .{ dst, &rand });
        try cwd.writeFile(io, .{ .sub_path = tmp, .data = pem });
        std.Io.Dir.rename(cwd, tmp, cwd, dst, io) catch |e| {
            cwd.deleteFile(io, tmp) catch {};
            return e;
        };
    }
    return dir;
}

/// The host's DNS servers from /etc/resolv.conf, or Google's, as h9's CLI
/// does.
fn hostNameservers(arena: std.mem.Allocator, io: std.Io) error{OutOfMemory}![]const []const u8 {
    const fallback: []const []const u8 = &.{ "8.8.8.8", "8.8.4.4" };
    const text = std.Io.Dir.cwd().readFileAlloc(io, "/etc/resolv.conf", arena, .limited(64 << 10)) catch return fallback;
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        var words = std.mem.tokenizeAny(u8, l, " \t\r");
        const w = words.next() orelse continue;
        if (!std.mem.eql(u8, w, "nameserver")) continue;
        const addr = words.next() orelse continue;
        try out.append(arena, addr);
    }
    return if (out.items.len == 0) fallback else out.items;
}

test exitCode {
    try std.testing.expectEqual(@as(u8, 0), exitCode(.{ .exited = "" }));
    try std.testing.expectEqual(@as(u8, 3), exitCode(.{ .exited = "3" }));
    try std.testing.expectEqual(@as(u8, 1), exitCode(.{ .exited = "boom" }));
    try std.testing.expectEqual(@as(u8, 124), exitCode(.{ .killed = "h9: timeout" }));
}

test "Host.options adds the proxy and CA" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const h: Host = .{ .https_proxy = "http://proxy:3128", .ca_pem = "x", .ca_dir = "/cache/ca/0011", .nameservers = &.{"1.1.1.1"} };
    const o = try h.options(a.allocator(), std.testing.io, .{
        .env = &.{.{ .name = "HOME", .value = "/root" }},
        .stdio = undefined,
    });
    try std.testing.expectEqualStrings("HOME", o.env[0].name);
    try std.testing.expectEqualStrings("HTTPS_PROXY", o.env[1].name);
    try std.testing.expectEqualStrings(guest_ca_file, o.env[4].value);
    try std.testing.expectEqualStrings("#L/h9x/ca", o.mounts[0].dst);
    try std.testing.expectEqualStrings("#L/etc/ssl/certs", o.mounts[1].dst);
    try std.testing.expectEqualStrings("1.1.1.1", o.nameservers[0]);
}

/// A fake certificate's PEM, whose DER is `der`.
fn testPem(arena: std.mem.Allocator, der: []const u8) ![]const u8 {
    var b: Merge = .{};
    try b.addDer(arena, der);
    return b.out.items;
}

test "Merge keeps each certificate once and drops other text" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const one = try testPem(ar, "cert one");
    const two = try testPem(ar, "cert two");
    // Unwrapped base64 with CRLFs, as some bundles have it.
    const one_crlf = "-----BEGIN CERTIFICATE-----\r\nY2VydCBvbmU=\r\n-----END CERTIFICATE-----\r\n";
    var b: Merge = .{};
    try b.addPem(ar, try std.mem.concat(ar, u8, &.{ "# a comment\n", one, "-----BEGIN CERTIFICATE-----\n!!\n-----END CERTIFICATE-----\n" }));
    try b.addPem(ar, try std.mem.concat(ar, u8, &.{ one_crlf, two, one }));
    try std.testing.expectEqual(@as(usize, 2), b.count);
    try std.testing.expectEqualStrings(try std.mem.concat(ar, u8, &.{ one, two }), b.out.items);
    try std.testing.expectEqual(@as(?[]const u8, null), try normalizePem(ar, "no certificates here"));
}

test "a machine's CA bundle is its root's with the host's roots added" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", ar);
    const public = try testPem(ar, "public root");
    const proxy = try testPem(ar, "proxy root");
    const app = try testPem(ar, "app layer root");
    try tmp.dir.createDirPath(io, "root/etc/ssl/certs");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/etc/ssl/certs/ca-certificates.crt", .data = public });
    try tmp.dir.createDirPath(io, "layer/etc/ssl/certs");
    try tmp.dir.writeFile(io, .{ .sub_path = "layer/etc/ssl/certs/ca-bundle.crt", .data = try std.mem.concat(ar, u8, &.{ public, app }) });

    const cache_dir = try std.fs.path.join(ar, &.{ base, "ca" });
    const host_dir = try writeBundle(ar, io, cache_dir, proxy, proxy);
    const h: Host = .{ .ca_pem = proxy, .ca_cache = cache_dir, .ca_dir = host_dir };
    const root = try std.fs.path.join(ar, &.{ base, "root" });
    const layer = try std.fs.path.join(ar, &.{ base, "layer" });
    const d = (try h.bundleDir(ar, io, &.{
        .{ .kind = .dir, .src = root, .dst = "#L", .access = .ro },
        .{ .kind = .dir, .src = layer, .dst = "#L", .access = .up },
        .{ .kind = .dir, .src = layer, .dst = "#L/elsewhere", .access = .ro },
    })).?;
    try std.testing.expect(!std.mem.eql(u8, d, host_dir));
    for (ca_names) |name| {
        const got = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(ar, &.{ d, name }), ar, .unlimited);
        try std.testing.expectEqualStrings(try std.mem.concat(ar, u8, &.{ public, app, proxy }), got);
    }
    // The same inputs give the same directory, without writing it again.
    try std.testing.expectEqualStrings(d, (try h.bundleDir(ar, io, &.{ .{ .kind = .dir, .src = root, .dst = "#L", .access = .ro }, .{ .kind = .dir, .src = layer, .dst = "#L", .access = .up } })).?);
    // A root with no bundle gets the host's roots alone, and no host roots
    // means no bundle.
    try std.testing.expectEqualStrings(host_dir, (try h.bundleDir(ar, io, &.{.{ .kind = .dir, .src = cache_dir, .dst = "#L", .access = .ro }})).?);
    const none: Host = .{};
    try std.testing.expectEqual(@as(?[]const u8, null), try none.bundleDir(ar, io, &.{.{ .kind = .dir, .src = root, .dst = "#L", .access = .ro }}));
}

test "a root's bundle that's a symlink isn't read" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", ar);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.pem", .data = try testPem(ar, "a host file") });
    try tmp.dir.createDirPath(io, "root/etc/ssl/certs");
    try tmp.dir.symLink(io, try std.fs.path.join(ar, &.{ base, "outside.pem" }), "root/etc/ssl/certs/ca-certificates.crt", .{});
    if (readBeneath(ar, io, try std.fs.path.join(ar, &.{ base, "root" }), root_bundles[0])) |_| return error.TestUnexpectedResult else |_| {}
}

test "the host's trust store reads as PEM" {
    // CI's Linux runners have a system bundle; elsewhere there may be none.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    std.Io.Dir.cwd().access(std.testing.io, "/etc/ssl/certs/ca-certificates.crt", .{}) catch return error.SkipZigTest;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const pem = (try hostRoots(a.allocator(), std.testing.io)).?;
    try std.testing.expect(std.mem.startsWith(u8, pem, "-----BEGIN CERTIFICATE-----\n"));
    try std.testing.expect(std.mem.count(u8, pem, "-----END CERTIFICATE-----\n") > 10);
}

// The test binary links h9's libkern, which calls back into Zig code that
// only `Machine.init` and `Machine.run` reach; reference them so it's there
// even when no test starts a machine.
test {
    _ = &h9.Machine.init;
    _ = &h9.Machine.run;
}
