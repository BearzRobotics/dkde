// SPDX-License-Identifier: GPL-2.0-or-later
//! What a PDF's signatures say, and whether the signed bytes are still the
//! ones that were signed. It runs on a thread of its own (`common.background`):
//! every signature opens the file again and hashes it.
//!
//! The rules (pdf-zig's docs/HANDOFF-viewer.md): nothing is ever called
//! "valid". Whether the signed bytes are unaltered, who signed, whether that
//! certificate was revoked, and what changed afterwards are separate answers.
//! dkde trusts no certificate (that is the user's choice, and nothing makes it
//! yet), so who signed is always "not checked". What a signature names about
//! itself is a claim: anyone can write anything there.

const std = @import("std");
const pdf = @import("pdf");
const backend = @import("pdf_openssl");
const common = @import("common");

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

fn say(w: *std.Io.Writer.Allocating, comptime fmt: []const u8, args: anytype) void {
    w.writer.print(fmt, args) catch {};
}

/// The report for the file `bytes`, as text for a window. The caller frees it.
/// `bytes` stay as they are; nothing is written anywhere.
pub fn report(gpa: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![]u8 {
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
    say(&out, "{s}\n{s}\n", .{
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
        switch (checked.integrity) {
            .intact => |e| {
                say(&out, "   {s}\n", .{tr("Signed bytes: unaltered since signing, by the key in the certificate it carries.")});
                say(&out, "   {s}\n", .{tr("Who signed: NOT CHECKED. Anyone can make a certificate in any name.")});
                if (checked.weak.any()) say(&out, "   {s}\n", .{tr("This signature uses an old or weak method (a short key, or MD5 or SHA-1).")});
                if (!e.certificate_bound) say(&out, "   {s}\n", .{tr("It does not say which certificate is its own, so another with the same key could stand in for it.")});
            },
            .altered => say(&out, "   {s}\n", .{tr("Signed bytes: ALTERED, or this is not the signature of that certificate.")}),
            .not_checked => |why| say(&out, "   {s} ({t})\n", .{ tr("Signed bytes: not checked"), why }),
        }
        say(&out, "   {s}\n", .{tr("Revoked: not checked. Nothing is fetched from the network.")});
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
    const text = try report(a, "not a pdf at all");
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
        self.text = report(gpa, self.bytes) catch null;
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
    const text = try report(a, signed_pdf);
    defer a.free(text);
    try std.testing.expect(contains(text, "unaltered since signing"));
    try std.testing.expect(contains(text, "Who signed: NOT CHECKED"));
    try std.testing.expect(contains(text, "Name it gives: Alice"));
    try std.testing.expect(!contains(text, "ALTERED"));
    try std.testing.expect(!contains(text, "valid"));
}

test "a changed byte inside what was signed is reported" {
    const a = std.testing.allocator;
    const text = try report(a, tampered_pdf);
    defer a.free(text);
    try std.testing.expect(contains(text, "Signed bytes: ALTERED"));
    try std.testing.expect(!contains(text, "unaltered since signing"));
}

test "text added after the signature is reported as a change" {
    const a = std.testing.allocator;
    const text = try report(a, appended_pdf);
    defer a.free(text);
    try std.testing.expect(contains(text, "CHANGED AFTER SIGNING"));
}

test "a file with no signature says none were found" {
    const a = std.testing.allocator;
    const text = try report(a, @embedFile("testdata/unsigned.pdf"));
    defer a.free(text);
    try std.testing.expect(contains(text, "No signatures were found"));
}
