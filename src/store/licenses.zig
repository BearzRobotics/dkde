// SPDX-License-Identifier: GPL-2.0-or-later
//! Which packages are free software, from the repository's own `licenses.json`, and what each licence means.
//!
//! dkbuild publishes `licenses.json` and `licenses.json.sig` beside `catalog.json`. The verdict (free, nonfree,
//! unknown) is dkbuild's: this file only reads it and shows it. The file is trusted only when its signature (the
//! base64 of an RSA SHA-256 signature, made with the key apk checks Packages.adb with) matches a key in
//! /etc/apk/keys; otherwise it is ignored. `unknown` means not reviewed yet, never non-free.
//!
//! The licence summaries are static text in the manner of choosealicense.com (what a licence permits, requires and
//! forbids), keyed by SPDX identifier, so they need no network.

const std = @import("std");
const rsa = std.crypto.Certificate.rsa;

pub const Status = enum { unknown, free, nonfree };

pub const Row = struct {
    package: []const u8,
    license: []const u8 = "",
    status: []const u8 = "unknown",
    reason: []const u8 = "",

    pub fn verdict(self: Row) Status {
        return std.meta.stringToEnum(Status, self.status) orelse .unknown;
    }
};

pub const max_bytes: usize = 8 * 1024 * 1024;

// ---- signature ---------------------------------------------------------------------------------------------

pub const KeyError = error{ BadKey, BadSignature, Unsupported };

fn readLength(der: []const u8, pos: *usize) ?usize {
    if (pos.* >= der.len) return null;
    const b = der[pos.*];
    pos.* += 1;
    if (b < 0x80) return b;
    const n = b & 0x7f;
    if (n == 0 or n > 4 or pos.* + n > der.len) return null;
    var len: usize = 0;
    for (der[pos.* .. pos.* + n]) |x| len = (len << 8) | x;
    pos.* += n;
    return len;
}

/// The RSAPublicKey DER inside a SubjectPublicKeyInfo (what a "BEGIN PUBLIC KEY" block holds).
fn rsaKeyOf(spki: []const u8) ?[]const u8 {
    var pos: usize = 0;
    if (pos >= spki.len or spki[pos] != 0x30) return null;
    pos += 1;
    _ = readLength(spki, &pos) orelse return null;
    // AlgorithmIdentifier: skip it whole.
    if (pos >= spki.len or spki[pos] != 0x30) return null;
    pos += 1;
    const alg = readLength(spki, &pos) orelse return null;
    if (pos + alg > spki.len) return null;
    pos += alg;
    if (pos >= spki.len or spki[pos] != 0x03) return null;
    pos += 1;
    const bits = readLength(spki, &pos) orelse return null;
    if (bits < 2 or pos + bits > spki.len or spki[pos] != 0) return null;
    return spki[pos + 1 .. pos + bits];
}

/// The DER of the first PEM block of `pem`, in `buf`.
fn pemBody(pem: []const u8, buf: []u8) ?[]const u8 {
    const begin = std.mem.indexOf(u8, pem, "-----BEGIN PUBLIC KEY-----") orelse return null;
    const start = begin + "-----BEGIN PUBLIC KEY-----".len;
    const end = std.mem.indexOfPos(u8, pem, start, "-----END PUBLIC KEY-----") orelse return null;
    var clean: [4096]u8 = undefined;
    var n: usize = 0;
    for (pem[start..end]) |c| {
        if (std.ascii.isWhitespace(c)) continue;
        if (n >= clean.len) return null;
        clean[n] = c;
        n += 1;
    }
    const size = std.base64.standard.Decoder.calcSizeForSlice(clean[0..n]) catch return null;
    if (size > buf.len) return null;
    std.base64.standard.Decoder.decode(buf[0..size], clean[0..n]) catch return null;
    return buf[0..size];
}

/// Whether `signature_b64` (base64 of an RSA SHA-256 PKCS#1 v1.5 signature) is a valid signature of `data` by the
/// key in `pem`. Keys of 1024 to 4096 bits.
pub fn verifyWith(pem: []const u8, data: []const u8, signature_b64: []const u8) KeyError!void {
    var der_buf: [1024]u8 = undefined;
    const spki = pemBody(pem, &der_buf) orelse return error.BadKey;
    const key_der = rsaKeyOf(spki) orelse return error.BadKey;
    const comps = rsa.PublicKey.parseDer(key_der) catch return error.BadKey;
    var sig_buf: [1024]u8 = undefined;
    const trimmed = std.mem.trim(u8, signature_b64, " \t\r\n");
    const sig_len = std.base64.standard.Decoder.calcSizeForSlice(trimmed) catch return error.BadSignature;
    if (sig_len > sig_buf.len) return error.BadSignature;
    std.base64.standard.Decoder.decode(sig_buf[0..sig_len], trimmed) catch return error.BadSignature;
    const sig = sig_buf[0..sig_len];
    if (sig.len != comps.modulus.len) return error.BadSignature;
    if (comps.exponent.len > comps.modulus.len) return error.BadKey;
    switch (comps.modulus.len) {
        inline 128, 256, 384, 512 => |len| {
            const pk = rsa.PublicKey.fromBytes(comps.exponent, comps.modulus) catch return error.BadKey;
            rsa.PKCS1v1_5Signature.verify(len, sig[0..len], data, pk, std.crypto.hash.sha2.Sha256) catch return error.BadSignature;
        },
        else => return error.Unsupported,
    }
}

/// `verifyWith` for each key file of `key_dir` (apk's /etc/apk/keys): true when any matches.
pub fn verifyAgainstKeys(gpa: std.mem.Allocator, key_dir: []const u8, data: []const u8, signature_b64: []const u8) bool {
    const io = @import("common").fsio.io();
    var dir = std.Io.Dir.cwd().openDir(io, key_dir, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".pub")) continue;
        const path = std.fmt.allocPrint(gpa, "{s}/{s}", .{ key_dir, entry.name }) catch continue;
        defer gpa.free(path);
        const pem = (@import("common").fsio.readFile(gpa, path, 16 * 1024) catch null) orelse continue;
        defer gpa.free(pem);
        if (verifyWith(pem, data, signature_b64)) |_| return true else |_| {}
    }
    return false;
}

// ---- the file ----------------------------------------------------------------------------------------------

pub const Parsed = struct {
    parsed: std.json.Parsed([]const Row),

    pub fn rows(self: Parsed) []const Row {
        return self.parsed.value;
    }

    pub fn deinit(self: *Parsed) void {
        self.parsed.deinit();
    }
};

pub fn parse(gpa: std.mem.Allocator, text: []const u8) !Parsed {
    return .{ .parsed = try std.json.parseFromSlice([]const Row, gpa, text, .{ .ignore_unknown_fields = true }) };
}

// ---- licence expressions -----------------------------------------------------------------------------------

/// The identifiers in an SPDX expression ("MIT OR Apache-2.0", "(GPL-2.0-only AND BSD-3-Clause) WITH x"), in order,
/// without duplicates. Operators, brackets and "WITH exception" are dropped. At most `out.len` come back.
pub fn parts(expr: []const u8, out: [][]const u8) [][]const u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, expr, " \t()");
    var after_with = false;
    while (it.next()) |tok| {
        if (after_with) {
            after_with = false;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(tok, "WITH")) {
            after_with = true;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(tok, "OR") or std.ascii.eqlIgnoreCase(tok, "AND")) continue;
        var seen = false;
        for (out[0..n]) |x| {
            if (std.mem.eql(u8, x, tok)) seen = true;
        }
        if (seen) continue;
        if (n >= out.len) break;
        out[n] = tok;
        n += 1;
    }
    return out[0..n];
}

// ---- summaries ---------------------------------------------------------------------------------------------

pub const Summary = struct {
    /// The SPDX base identifier ("GPL-3.0"; "-only", "-or-later" and "+" are left off).
    id: []const u8,
    name: []const u8,
    about: []const u8,
    permits: []const []const u8,
    requires: []const []const u8,
    forbids: []const []const u8,
};

const commercial = "Commercial use";
const modify = "Modification";
const distribute = "Distribution";
const private_use = "Private use";
const patent = "Patent use (an express grant)";
const notice = "Keep the copyright and licence notice";
const changes = "State what you changed";
const source = "Share the source of what you distribute";
const same = "Share changes under the same licence";
const same_lib = "Share changes to the library under the same licence";
const same_file = "Share changes to each file under the same licence";
const network = "Using it over a network counts as distributing it";
const liability = "No liability";
const warranty = "No warranty";
const trademark = "No use of the authors' trademarks";

const plain_permits = &[_][]const u8{ commercial, modify, distribute, private_use };

pub const table = [_]Summary{
    .{ .id = "GPL-3.0", .name = "GNU General Public License v3", .about = "Strong copyleft: you may use and change it freely, but anything you distribute that contains it must also be GPL, with its source.", .permits = &.{ commercial, modify, distribute, patent, private_use }, .requires = &.{ notice, changes, source, same }, .forbids = &.{ liability, warranty } },
    .{ .id = "GPL-2.0", .name = "GNU General Public License v2", .about = "Strong copyleft: you may use and change it freely, but anything you distribute that contains it must also be GPL, with its source.", .permits = plain_permits, .requires = &.{ notice, changes, source, same }, .forbids = &.{ liability, warranty } },
    .{ .id = "AGPL-3.0", .name = "GNU Affero General Public License v3", .about = "Like the GPL, and also covers programs people use over a network: if you run a changed version as a service, you must offer its source to the users.", .permits = &.{ commercial, modify, distribute, patent, private_use }, .requires = &.{ notice, changes, source, same, network }, .forbids = &.{ liability, warranty } },
    .{ .id = "LGPL-3.0", .name = "GNU Lesser General Public License v3", .about = "Weak copyleft for libraries: programs may use the library under any licence, but changes to the library itself must stay LGPL.", .permits = &.{ commercial, modify, distribute, patent, private_use }, .requires = &.{ notice, changes, source, same_lib }, .forbids = &.{ liability, warranty } },
    .{ .id = "LGPL-2.1", .name = "GNU Lesser General Public License v2.1", .about = "Weak copyleft for libraries: programs may use the library under any licence, but changes to the library itself must stay LGPL.", .permits = plain_permits, .requires = &.{ notice, changes, source, same_lib }, .forbids = &.{ liability, warranty } },
    .{ .id = "LGPL-2.0", .name = "GNU Library General Public License v2", .about = "The older form of the LGPL: weak copyleft for libraries.", .permits = plain_permits, .requires = &.{ notice, changes, source, same_lib }, .forbids = &.{ liability, warranty } },
    .{ .id = "MPL-2.0", .name = "Mozilla Public License 2.0", .about = "File-level copyleft: changes to the licensed files stay MPL, but they can be combined with files under other licences.", .permits = &.{ commercial, modify, distribute, patent, private_use }, .requires = &.{ notice, source, same_file }, .forbids = &.{ liability, warranty, trademark } },
    .{ .id = "Apache-2.0", .name = "Apache License 2.0", .about = "Permissive: do almost anything with it, including an express patent grant, as long as you keep the notices and state your changes.", .permits = &.{ commercial, modify, distribute, patent, private_use }, .requires = &.{ notice, changes }, .forbids = &.{ liability, warranty, trademark } },
    .{ .id = "MIT", .name = "MIT License", .about = "Permissive and short: do almost anything with it as long as the copyright and licence notice stay with it.", .permits = plain_permits, .requires = &.{notice}, .forbids = &.{ liability, warranty } },
    .{ .id = "BSD-2-Clause", .name = "BSD 2-Clause \"Simplified\" License", .about = "Permissive: do almost anything with it as long as the copyright notice and the disclaimer stay with it.", .permits = plain_permits, .requires = &.{notice}, .forbids = &.{ liability, warranty } },
    .{ .id = "BSD-3-Clause", .name = "BSD 3-Clause \"New\" License", .about = "Permissive, like BSD 2-Clause, and the authors' names may not be used to promote products made from it.", .permits = plain_permits, .requires = &.{notice}, .forbids = &.{ liability, warranty, trademark } },
    .{ .id = "ISC", .name = "ISC License", .about = "Permissive and very short, like the MIT licence: keep the notice and do what you like.", .permits = plain_permits, .requires = &.{notice}, .forbids = &.{ liability, warranty } },
    .{ .id = "Zlib", .name = "zlib License", .about = "Permissive: do what you like, do not claim you wrote it, mark changed versions as changed, and keep the notice in source.", .permits = plain_permits, .requires = &.{ notice, changes }, .forbids = &.{ liability, warranty } },
    .{ .id = "BSL-1.0", .name = "Boost Software License 1.0", .about = "Permissive: like MIT, and the notice is only needed in source form, not in compiled programs.", .permits = plain_permits, .requires = &.{notice}, .forbids = &.{ liability, warranty } },
    .{ .id = "CC0-1.0", .name = "Creative Commons Zero 1.0", .about = "A public-domain dedication: the author gives up their rights as far as the law allows. Do what you like.", .permits = plain_permits, .requires = &.{}, .forbids = &.{ liability, warranty, trademark } },
    .{ .id = "Unlicense", .name = "The Unlicense", .about = "A public-domain dedication: do what you like with it.", .permits = plain_permits, .requires = &.{}, .forbids = &.{ liability, warranty } },
    .{ .id = "OFL-1.1", .name = "SIL Open Font License 1.1", .about = "For fonts: use, study, change and redistribute them, but not sell the font on its own, and changed versions may not use the original name.", .permits = &.{ commercial, modify, distribute, private_use }, .requires = &.{ notice, same }, .forbids = &.{ liability, warranty } },
};

/// The identifier without a version suffix style ("GPL-3.0-or-later", "GPL-3.0-only", "GPL-3.0+" all give "GPL-3.0"),
/// and the older "GPL-2.0" spellings of "-only".
pub fn base(id: []const u8) []const u8 {
    var s = id;
    for ([_][]const u8{ "-or-later", "-only" }) |suffix| {
        if (std.mem.endsWith(u8, s, suffix)) s = s[0 .. s.len - suffix.len];
    }
    if (std.mem.endsWith(u8, s, "+")) s = s[0 .. s.len - 1];
    return s;
}

pub fn summaryFor(id: []const u8) ?*const Summary {
    const b = base(id);
    for (&table) |*s| if (std.ascii.eqlIgnoreCase(s.id, b)) return s;
    if (std.ascii.eqlIgnoreCase(b, "public-domain") or std.ascii.eqlIgnoreCase(b, "PD")) return summaryFor("CC0-1.0");
    return null;
}

/// "or later" / "only" as a sentence for a GNU licence, else "".
pub fn versionNote(id: []const u8) []const u8 {
    if (std.mem.endsWith(u8, id, "-or-later") or std.mem.endsWith(u8, id, "+")) return "You may use this version or any later one.";
    if (std.mem.endsWith(u8, id, "-only")) return "Only this version applies.";
    return "";
}

pub fn fullTextUrl(buf: []u8, id: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "https://spdx.org/licenses/{s}.html", .{id}) catch "https://spdx.org/licenses/";
}

// ---- tests -------------------------------------------------------------------------------------------------


pub const test_pem =
    \\-----BEGIN PUBLIC KEY-----
    \\MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAr9b7k2SeNy+DH9Rl+y8K
    \\MzY2LpnI4t/p6Kqo9pSxOJGrO3eK1dTpy92mi47G7ZcfJiIvUCtRACsk9XgXXtX+
    \\1udQRpiIGlzvpxvVMZRHjymzOO3AxUwAozGpmlp3L6ef2Px8/Y91yviY/8CqNj24
    \\A++byRidgS8J/RQijZNLPXYuyNOrbylzSVRqvYCmeKMh+PlnAuBLKylcaKcRPqvs
    \\svDBGqerjL8E/Z7f7KP6pncWuRNKA5oWPcnG6xjRJmS5slkAj0CWNEBGLSTpzLNi
    \\IQCJ2PErYvUmEfYX4jCe6CS9LO87ct5fWXoHeLCCnryxsSSYOMM2rVCcFvZriY0T
    \\HwIDAQAB
    \\-----END PUBLIC KEY-----
;
pub const test_data = "[{\"package\":\"a\"}]";
pub const test_sig = "ZPwrN6X5jgQ9rqpcimX6p588dGeq69PxRQL8C7XaYjXPmLOJzuFDQE71Pbi4RXnH2JvMxV3lBLOKSvf1DKSVEgHldVKWWqIkxcD4eG9lMGCNmOinNy13VsttGMTID2scRkduV9A7Eafk5UWbhEl3tm2f2Bb7LvUCUF4/9kGWgssZW8wlpzFlUMFg1mRkeep/MsIO4sDfKTK2FBlwvm4nOS9x/g43CBkX2VT20f8gV5aAjs9Mc4K+LpxkMZD8qbSnt9uVp3pclUmYZ08oeXUnhFRzfi34cim/BSOhr22veS8cjOWzg5NnlHjWpkxoZ7sh8ir8/xn2tDcsfzESA+ZfDg==";

test "a signature made with the key verifies, and nothing else does" {
    try verifyWith(test_pem, test_data, test_sig);
    // Changed data, a changed signature, a truncated one, none, and a bad key.
    try std.testing.expectError(error.BadSignature, verifyWith(test_pem, "[{\"package\":\"b\"}]", test_sig));
    var wrong: [test_sig.len]u8 = undefined;
    @memcpy(&wrong, test_sig);
    wrong[10] = if (wrong[10] == 'A') 'B' else 'A';
    try std.testing.expectError(error.BadSignature, verifyWith(test_pem, test_data, &wrong));
    try std.testing.expectError(error.BadSignature, verifyWith(test_pem, test_data, test_sig[0 .. test_sig.len - 8]));
    try std.testing.expectError(error.BadSignature, verifyWith(test_pem, test_data, ""));
    try std.testing.expectError(error.BadKey, verifyWith("not a key", test_data, test_sig));
    try std.testing.expectError(error.BadKey, verifyWith("-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----", test_data, test_sig));
}

test "the file reads, and an unknown status is not non-free" {
    const text =
        \\[{"package":"mpv","license":"GPL-2.0-or-later","status":"free","reason":""},
        \\ {"package":"firmware-linux","license":"custom:linux-firmware","status":"nonfree","reason":"binary blobs"},
        \\ {"package":"new","license":"","status":"unknown"},{"package":"odd","status":"banana"}]
    ;
    var p = try parse(std.testing.allocator, text);
    defer p.deinit();
    const r = p.rows();
    try std.testing.expectEqual(@as(usize, 4), r.len);
    try std.testing.expectEqual(Status.free, r[0].verdict());
    try std.testing.expectEqual(Status.nonfree, r[1].verdict());
    try std.testing.expectEqualStrings("binary blobs", r[1].reason);
    try std.testing.expectEqual(Status.unknown, r[2].verdict());
    try std.testing.expectEqual(Status.unknown, r[3].verdict());
    try std.testing.expectError(error.UnexpectedEndOfInput, parse(std.testing.allocator, "[{"));
}

test "licence expressions give their identifiers" {
    var buf: [8][]const u8 = undefined;
    const p = parts("(MIT OR Apache-2.0) AND GPL-2.0-only WITH Classpath-exception-2.0 AND MIT", &buf);
    try std.testing.expectEqual(@as(usize, 3), p.len);
    try std.testing.expectEqualStrings("MIT", p[0]);
    try std.testing.expectEqualStrings("Apache-2.0", p[1]);
    try std.testing.expectEqualStrings("GPL-2.0-only", p[2]);
    try std.testing.expectEqual(@as(usize, 0), parts("", &buf).len);
    try std.testing.expectEqual(@as(usize, 0), parts(" ( ) OR ", &buf).len);
}

test "summaries are found for every spelling, and custom licences have none" {
    for ([_][]const u8{ "GPL-3.0-or-later", "GPL-3.0-only", "GPL-3.0+", "gpl-3.0", "MIT", "Apache-2.0", "BSD-3-Clause", "LGPL-2.1-or-later", "public-domain" }) |id|
        try std.testing.expect(summaryFor(id) != null);
    try std.testing.expect(summaryFor("custom:linux-firmware") == null);
    try std.testing.expect(summaryFor("") == null);
    try std.testing.expectEqualStrings("GPL-3.0", base("GPL-3.0-or-later"));
    try std.testing.expect(versionNote("GPL-2.0-only").len > 0);
    try std.testing.expectEqualStrings("", versionNote("MIT"));
    // Every row of the table is complete.
    for (table) |s| {
        try std.testing.expect(s.name.len > 0 and s.about.len > 0 and s.permits.len > 0);
    }
}

test "fuzz: expressions and the signature reader never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [200]u8 = undefined;
            const n = smith.slice(&buf);
            var out: [6][]const u8 = undefined;
            _ = parts(buf[0..n], &out);
            _ = summaryFor(buf[0..n]);
            _ = base(buf[0..n]);
            _ = verifyWith(buf[0..n], "data", buf[0..n]) catch {};
        }
    }.run, .{ .corpus = &.{ "", "MIT OR (", "WITH", "-----BEGIN PUBLIC KEY-----\n-----END PUBLIC KEY-----" } });
}

// Against a real repository: DKDE_SIGNED_FILE (a file), DKDE_SIGNED_SIG (its .sig) and DKDE_SIGNED_KEY (the .pub key).
test "a real repository's signed file verifies" {
    const file = std.c.getenv("DKDE_SIGNED_FILE") orelse return error.SkipZigTest;
    const sig = std.c.getenv("DKDE_SIGNED_SIG") orelse return error.SkipZigTest;
    const key = std.c.getenv("DKDE_SIGNED_KEY") orelse return error.SkipZigTest;
    const fsio = @import("common").fsio;
    const gpa = std.testing.allocator;
    const data = (try fsio.readFile(gpa, std.mem.span(file), max_bytes)).?;
    defer gpa.free(data);
    const sigtext = (try fsio.readFile(gpa, std.mem.span(sig), 4096)).?;
    defer gpa.free(sigtext);
    const pem = (try fsio.readFile(gpa, std.mem.span(key), 8192)).?;
    defer gpa.free(pem);
    try verifyWith(pem, data, sigtext);
    data[0] ^= 1;
    try std.testing.expectError(error.BadSignature, verifyWith(pem, data, sigtext));
}
