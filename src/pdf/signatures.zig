// SPDX-License-Identifier: GPL-2.0-or-later
//! What a PDF's signatures say, and whether the signed bytes are still the
//! ones that were signed. It runs on a thread of its own (`common.background`):
//! every signature opens the file again and hashes it.
//!
//! The rules (pdf-zig's docs/HANDOFF-viewer.md): nothing is ever called
//! "valid". Whether the signed bytes are unaltered, who signed, whether that
//! certificate was revoked, and what changed afterwards are separate answers.
//! dkde trusts no certificate on its own: only those the user puts in the trust
//! folder (`trustDir`), and never one that a file carries. With none, who signed
//! is "not checked". What a signature names about itself is a claim: anyone can
//! write anything there.

const std = @import("std");
const pdf = @import("pdf");
const backend = @import("pdf_openssl");
const common = @import("common");
const glib = @import("glib2");

const tr = common.tr;

/// A file with more than this many bytes is not checked: it is hashed for each
/// signature.
pub const max_bytes: usize = 512 << 20;

/// Text from a file, with control characters, which could mislead (or redraw a
/// terminal in a log), and the ones that reorder text, shown as `?`.
fn printable(a: std.mem.Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var view = std.unicode.Utf8View.init(s) catch return "(not text)";
    var it = view.iterator();
    while (it.nextCodepointSlice()) |slice| {
        const c = std.unicode.utf8Decode(slice) catch 0;
        const control = c < 0x20 or (c >= 0x7f and c < 0xa0) or (c >= 0x200b and c <= 0x200f) or
            (c >= 0x202a and c <= 0x202e) or (c >= 0x2066 and c <= 0x2069);
        out.appendSlice(a, if (control) "?" else slice) catch return "(too long)";
    }
    return out.items;
}

/// A PDF date, `D:20240131120000Z`, as `2024-01-31 12:00`. Anything else as it is.
fn pdfDate(a: std.mem.Allocator, raw: []const u8) []const u8 {
    const s = if (std.mem.startsWith(u8, raw, "D:")) raw[2..] else raw;
    if (s.len < 12) return printable(a, raw);
    for (s[0..12]) |ch| if (!std.ascii.isDigit(ch)) return printable(a, raw);
    return std.fmt.allocPrint(a, "{s}-{s}-{s} {s}:{s}", .{ s[0..4], s[4..6], s[6..8], s[8..10], s[10..12] }) catch raw;
}

/// What the user trusts, as DER certificates. The folder `pdf-trust` in the
/// user's data folder holds the ones trusted for signers; its `time-stamps`
/// folder the ones trusted for time stamps. Each file is DER, or PEM with one
/// or more certificates. Nothing is ever added to them by the program.
pub const Trust = struct {
    signers: []const []const u8 = &.{},
    time_stamps: []const []const u8 = &.{},
    /// Seconds since 1970; the time the answers are for.
    now: i64 = 0,
};

pub fn trustDir(a: std.mem.Allocator) ?[]const u8 {
    const base = glib.getUserDataDir();
    return std.fmt.allocPrint(a, "{s}/dkde/pdf-trust", .{std.mem.span(base)}) catch null;
}

/// DER certificates from `text` if it is PEM, else `text` itself as one.
fn certificatesIn(a: std.mem.Allocator, out: *std.ArrayList([]const u8), text: []const u8) void {
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    if (std.mem.indexOf(u8, text, begin) == null) {
        if (text.len > 0 and text[0] == 0x30) out.append(a, text) catch {};
        return;
    }
    var rest = text;
    while (std.mem.indexOf(u8, rest, begin)) |at| {
        const body_start = at + begin.len;
        const stop = std.mem.indexOf(u8, rest[body_start..], end) orelse break;
        const body = rest[body_start .. body_start + stop];
        var clean: std.ArrayList(u8) = .empty;
        for (body) |ch| if (!std.ascii.isWhitespace(ch)) clean.append(a, ch) catch return;
        const size = std.base64.standard.Decoder.calcSizeForSlice(clean.items) catch {
            rest = rest[body_start + stop + end.len ..];
            continue;
        };
        const der = a.alloc(u8, size) catch return;
        if (std.base64.standard.Decoder.decode(der, clean.items)) |_| out.append(a, der) catch {} else |_| {}
        rest = rest[body_start + stop + end.len ..];
    }
}

fn certificatesFrom(a: std.mem.Allocator, dir: []const u8, out: *std.ArrayList([]const u8)) void {
    const io = common.fsio.io();
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    var count: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or count >= 256) continue;
        count += 1;
        const data = d.readFileAlloc(io, entry.name, a, .limited(1 << 20)) catch continue;
        certificatesIn(a, out, data);
    }
}

/// The user's trust folders, read; empty where there are none.
pub fn loadTrust(a: std.mem.Allocator, now: i64) Trust {
    const dir = trustDir(a) orelse return .{ .now = now };
    var signers: std.ArrayList([]const u8) = .empty;
    var stamps: std.ArrayList([]const u8) = .empty;
    certificatesFrom(a, dir, &signers);
    const sub = std.fmt.allocPrint(a, "{s}/time-stamps", .{dir}) catch return .{ .signers = signers.items, .now = now };
    certificatesFrom(a, sub, &stamps);
    return .{ .signers = signers.items, .time_stamps = stamps.items, .now = now };
}

fn day(a: std.mem.Allocator, seconds: i64) []const u8 {
    const secs: u64 = @intCast(std.math.clamp(seconds, 0, 253402300799));
    const yd = (std.time.epoch.EpochSeconds{ .secs = secs }).getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 }) catch "?";
}

fn say(w: *std.Io.Writer.Allocating, comptime fmt: []const u8, args: anytype) void {
    w.writer.print(fmt, args) catch {};
}

/// The report for the file `bytes`, as text for a window. The caller frees it.
/// `bytes` stay as they are; nothing is written anywhere.
pub fn report(gpa: std.mem.Allocator, bytes: []const u8, trust: Trust) std.mem.Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();

    if (bytes.len > max_bytes) {
        say(&out, "{s}\n", .{tr("This file is too large to check its signatures.")});
        return out.toOwnedSlice();
    }
    var doc = pdf.Document.open(gpa, bytes, .{}) catch |e| {
        say(&out, "{s} ({t})\n", .{ tr("The file could not be read to look at its signatures."), e });
        return out.toOwnedSlice();
    };
    defer doc.deinit();
    const list = pdf.pages.PageList.build(&doc) catch {
        say(&out, "{s}\n", .{tr("The file's pages could not be read.")});
        return out.toOwnedSlice();
    };
    const found = pdf.signature.list(a, &doc, list, .{}) catch return error.OutOfMemory;
    if (found.len == 0) {
        say(&out, "{s}\n\n{s}\n", .{
            tr("No signatures were found."),
            tr("That does not prove the file was never signed: a signature can be kept in ways that are not looked for."),
        });
        return out.toOwnedSlice();
    }
    const asked = trust.signers.len + trust.time_stamps.len > 0;
    say(&out, "{s}\n{s}\n", .{
        if (asked)
            tr("Whether the signed bytes are still the ones that were signed is checked. Who signed is checked only against the certificates you put in your trust folder; a name that is not backed by one is only what the signature says about itself.")
        else
            tr("Signatures are checked here for one thing only: whether the signed bytes are still the ones that were signed. Who signed is NOT checked: dkde trusts no certificate, so every name below is only what the signature says about itself."),
        tr("This checking is new and has not been reviewed by anyone independent. Do not rely on it where a mistake would matter."),
    });
    for (found, 1..) |s, n| {
        say(&out, "\n{d}. ", .{n});
        say(&out, "{s}", .{switch (s.kind) {
            .approval => tr("Signature"),
            .certification => tr("Certification (the author's signature)"),
            .usage_rights => tr("Usage rights"),
            .timestamp => tr("Time stamp"),
        }});
        if (s.field_name.len > 0) say(&out, " — {s}: {s}", .{ tr("field"), printable(a, s.field_name) });
        say(&out, "\n", .{});
        if (s.kind == .certification) {
            const allows = if (s.allowed) |al| switch (al) {
                .nothing => tr("no changes"),
                .forms_and_signing => tr("filling forms and signing"),
                .forms_signing_and_annotations => tr("filling forms, signing and annotating"),
            } else tr("something this program does not know");
            say(&out, "   {s}: {s}\n", .{ tr("It says it allows"), allows });
        }
        if (s.lock) |lock| say(&out, "   {s}: {d}{s}\n", .{ tr("Locks fields"), lock.fields.len, if (lock.complete) "" else "+" });
        const claims = [_]struct { []const u8, ?[]const u8 }{
            .{ tr("Name it gives"), s.claims.name },
            .{ tr("Date it gives"), s.claims.date },
            .{ tr("Reason it gives"), s.claims.reason },
            .{ tr("Place it gives"), s.claims.location },
            .{ tr("Contact it gives"), s.claims.contact },
        };
        for (claims, 0..) |claim, i| {
            const v = claim[1] orelse continue;
            say(&out, "   {s}: {s}\n", .{ claim[0], if (i == 1) pdfDate(a, v) else printable(a, v) });
        }
        switch (s.coverage) {
            .sound => say(&out, "   {s}\n", .{tr("What it covers: the file up to its own value.")}),
            .unsound => say(&out, "   {s} ({t})\n", .{ tr("It cannot be relied on: the part of the file it covers cannot be told"), s.coverage.unsound }),
        }
        const checked = pdf.verify.check(a, &doc, s, backend.verifier()) catch |e| {
            say(&out, "   {s} ({t})\n", .{ tr("Signed bytes: not checked"), e });
            continue;
        };
        var revocation_said = false;
        switch (checked.integrity) {
            .intact => |e| {
                say(&out, "   {s}\n", .{tr("Signed bytes: unaltered since signing, by the key in the certificate it carries.")});
                if (!asked) {
                    say(&out, "   {s}\n", .{tr("Who signed: NOT CHECKED. Anyone can make a certificate in any name.")});
                } else revocation_said = who(a, &out, &doc, found, s, checked, trust);
                if (checked.weak.any()) say(&out, "   {s}\n", .{tr("This signature uses an old or weak method (a short key, or MD5 or SHA-1).")});
                if (!e.certificate_bound) say(&out, "   {s}\n", .{tr("It does not say which certificate is its own, so another with the same key could stand in for it.")});
            },
            .altered => say(&out, "   {s}\n", .{tr("Signed bytes: ALTERED, or this is not the signature of that certificate.")}),
            .not_checked => |why| say(&out, "   {s} ({t})\n", .{ tr("Signed bytes: not checked"), why }),
        }
        if (!revocation_said) say(&out, "   {s}\n", .{tr("Revoked: not checked. Nothing is fetched from the network.")});
        switch (s.after) {
            .unknown => {},
            .nothing => say(&out, "   {s}\n", .{tr("Nothing follows the signed bytes.")}),
            .changed => |c| {
                say(&out, "   {s}: {d} {s}\n", .{ tr("CHANGED AFTER SIGNING"), c.bytes, tr("bytes were added") });
                if (c.trailer) say(&out, "   {s}\n", .{tr("The file's trailer points elsewhere than the signed one did.")});
                say(&out, "   {s}\n", .{tr("Whether the changes were allowed is not judged here.")});
            },
        }
    }
    return out.toOwnedSlice();
}

/// Whether the signer's certificate leads to one the user trusts, and what is
/// known of its revocation, written as lines. True when it said something about
/// revocation. Nothing is fetched: what the file carries is all there is.
fn who(a: std.mem.Allocator, out: *std.Io.Writer.Allocating, doc: *pdf.Document, found: []const pdf.signature.Signature, s: pdf.signature.Signature, checked: pdf.verify.Report, trust: Trust) bool {
    const t = pdf.trust.check(a, doc, found, s, checked, backend.verifier(), backend.judge(), .{
        .anchors = trust.signers,
        .trusted_certificates = trust.signers,
        .time_stamp_anchors = trust.time_stamps,
        .now = trust.now,
    }) catch {
        say(out, "   {s}\n", .{tr("Who signed: not checked (the check failed).")});
        return false;
    };
    switch (t.time_from) {
        .now => {},
        else => say(out, "   {s} {s}, {s}\n", .{ tr("Checked as at"), day(a, t.time), tr("which a time stamp proves.") }),
    }
    switch (t.chain) {
        .trusted => say(out, "   {s}\n", .{tr("Who signed: the certificate leads to one you trust. The names in it are then as good as that certificate.")}),
        .untrusted => |why| say(out, "   {s} ({t})\n", .{ tr("Who signed: NOT TRUSTED: the certificate does not lead to one you trust"), why }),
        .not_checked => |why| say(out, "   {s} ({t})\n", .{ tr("Who signed: not checked"), why }),
    }
    if (t.chain != .trusted) return false;
    if (!checked_bound(checked)) say(out, "   {s}\n", .{tr("The signature does not say which certificate is its own, so the name may not be the signer's.")});
    switch (t.revocation) {
        .not_revoked => |r| say(out, "   {s} {s}{s}\n", .{ tr("Revoked: not, by data from"), day(a, r.as_of), tr(", which says nothing of later.") }),
        .revoked => |r| say(out, "   {s} {s}\n", .{ tr("REVOKED on"), day(a, r.at) }),
        .revoked_later => |r| say(out, "   {s} {s}, {s}\n", .{ tr("Revoked on"), day(a, r.at), tr("after the time checked.") }),
        .not_checked => say(out, "   {s}\n", .{tr("Revoked: NOT CHECKED, for want of data. That does not mean it was not revoked.")}),
    }
    return true;
}

fn checked_bound(checked: pdf.verify.Report) bool {
    return switch (checked.integrity) {
        .intact => |e| e.certificate_bound,
        else => true,
    };
}

/// Whether the file holds a signature or certification, or can say so cheaply:
/// a signature field with a value, or permissions (`DocMDP`) in the catalog. No
/// hashing, so it may run where the window is. A signature that only the
/// listing finds is missed; that costs a warning, not a file.
pub fn isSigned(doc: *pdf.Document, fields: []const pdf.form.Field) bool {
    if (doc.catalog()) |cat| {
        if (doc.get(cat, "Perms") != null) return true;
    }
    for (fields) |f| {
        if (f.kind != .signature) continue;
        switch (doc.getObject(f.num)) {
            .dict => |d| if (doc.get(d, "V")) |v| switch (v) {
                .null => {},
                else => return true,
            },
            else => {},
        }
    }
    return false;
}

test "a file without signatures says so" {
    const a = std.testing.allocator;
    const text = try report(a, "not a pdf at all", .{});
    defer a.free(text);
    try std.testing.expect(text.len > 0);
}

test "text from a file loses the characters that reorder it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a?b", printable(arena.allocator(), "a\u{202e}b"));
    try std.testing.expectEqualStrings("2024-01-31 12:00", pdfDate(arena.allocator(), "D:20240131120000Z"));
}

/// A check running away from the window. It has its own copy of the file, so
/// the document can be edited, or the tab closed, meanwhile.
pub const Check = struct {
    job: common.background.Job,
    bytes: []u8,
    text: ?[]u8 = null,
    owner: *anyopaque,

    const gpa = std.heap.c_allocator;

    pub fn create(owner: *anyopaque, finish: *const fn (*common.background.Job) void, bytes: []const u8) !*Check {
        const copy = try gpa.dupe(u8, bytes);
        errdefer gpa.free(copy);
        const self = try gpa.create(Check);
        self.* = .{ .job = .{ .work = work, .finish = finish }, .bytes = copy, .owner = owner };
        return self;
    }

    pub fn destroy(self: *Check) void {
        if (self.text) |t| gpa.free(t);
        gpa.free(self.bytes);
        gpa.destroy(self);
    }

    fn work(job: *common.background.Job) void {
        const self: *Check = @fieldParentPtr("job", job);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const now = @divTrunc(glib.getRealTime(), std.time.us_per_s);
        self.text = report(gpa, self.bytes, loadTrust(arena.allocator(), now)) catch null;
    }
};

const signed_pdf = @embedFile("testdata/signed.pdf");
const tampered_pdf = @embedFile("testdata/tampered.pdf");
const appended_pdf = @embedFile("testdata/appended.pdf");

fn contains(text: []const u8, what: []const u8) bool {
    return std.mem.indexOf(u8, text, what) != null;
}

test "a signed file is unaltered, and who signed is never called checked" {
    const a = std.testing.allocator;
    const text = try report(a, signed_pdf, .{});
    defer a.free(text);
    try std.testing.expect(contains(text, "unaltered since signing"));
    try std.testing.expect(contains(text, "Who signed: NOT CHECKED"));
    try std.testing.expect(contains(text, "Name it gives: Alice"));
    try std.testing.expect(!contains(text, "ALTERED"));
    try std.testing.expect(!contains(text, "valid"));
}

test "a changed byte inside what was signed is reported" {
    const a = std.testing.allocator;
    const text = try report(a, tampered_pdf, .{});
    defer a.free(text);
    try std.testing.expect(contains(text, "Signed bytes: ALTERED"));
    try std.testing.expect(!contains(text, "unaltered since signing"));
}

test "text added after the signature is reported as a change" {
    const a = std.testing.allocator;
    const text = try report(a, appended_pdf, .{});
    defer a.free(text);
    try std.testing.expect(contains(text, "CHANGED AFTER SIGNING"));
}

test "a file with no signature says none were found" {
    const a = std.testing.allocator;
    const text = try report(a, @embedFile("testdata/unsigned.pdf"), .{});
    defer a.free(text);
    try std.testing.expect(contains(text, "No signatures were found"));
}

const signer_der = @embedFile("testdata/signer.der");
const signer_pem = @embedFile("testdata/signer.pem");
/// Just after the test file was signed (2026-12-01).
const test_now: i64 = 1796166000;

test "a certificate the user trusts is what makes who signed known" {
    const a = std.testing.allocator;
    const text = try report(a, signed_pdf, .{ .signers = &.{signer_der}, .now = test_now });
    defer a.free(text);
    try std.testing.expect(contains(text, "leads to one you trust"));
    // Nothing is fetched, so revocation is never claimed to be clear.
    try std.testing.expect(contains(text, "Revoked: NOT CHECKED"));
    try std.testing.expect(!contains(text, "Who signed: NOT CHECKED"));
}

test "another certificate than the signer's does not make the signer trusted" {
    const a = std.testing.allocator;
    var other = signer_der.*;
    // Same shape, but not that certificate.
    other[other.len - 1] ^= 0xff;
    const text = try report(a, signed_pdf, .{ .signers = &.{&other}, .now = test_now });
    defer a.free(text);
    try std.testing.expect(!contains(text, "leads to one you trust"));
}

test "a PEM file gives the same certificates as the DER one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var found: std.ArrayList([]const u8) = .empty;
    certificatesIn(arena.allocator(), &found, signer_pem);
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqualSlices(u8, signer_der, found.items[0]);
}
