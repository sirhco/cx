//! HTML to markdown for `web_fetch`. The input is untrusted bytes from the network, so
//! the converter is a single forward scan with no recursion: every loop advances the
//! cursor, nesting is tracked with saturating counters (`max_depth`), and the output
//! stops at `max_output_bytes`. Malformed markup never fails; it degrades to text.
//!
//! - `<script>`, `<style>`, `<noscript>`, `<svg>`, `<template>` and comments are dropped,
//!   content included. An unterminated tag or comment drops the rest of the input.
//! - `h1`-`h6` become `#` headings, `a[href]` becomes `[text](href)`. A `javascript:`,
//!   `vbscript:` or `data:` href keeps only the link text.
//! - Block elements (`p`, `div`, `li`, `tr`, ...) and `br` become line breaks, `li`
//!   becomes `- `, `pre` becomes a fenced block and inline `code` gets backticks.
//! - Entities `&amp; &lt; &gt; &quot; &#39; &apos; &nbsp; &#NNN; &#xHH;` are decoded;
//!   an invalid code point becomes U+FFFD.
//! - Runs of blank lines collapse to one. Decoded text never spells `<script`: that
//!   sequence (any case) is written `&lt;script`, so no markdown viewer runs it.
const std = @import("std");

/// The converted text stops here, followed by a notice.
pub const max_output_bytes = 2 << 20;
/// Nesting counters (lists, `pre`) saturate here; list indentation stops deeper.
pub const max_depth = 64;
const max_indent = 8;
/// Longest entity looked at, `&` to `;`.
const max_entity_len = 32;

const truncated_notice = "\n\n[converted text truncated at 2 MiB]\n";

const skipped = [_][]const u8{ "script", "style", "noscript", "svg", "template" };
const blocks = [_][]const u8{
    "p",       "div",      "section", "article",    "header", "footer", "nav",   "aside",
    "main",    "ul",       "ol",      "table",      "thead",  "tbody",  "tfoot", "blockquote",
    "form",    "fieldset", "figure",  "figcaption", "dl",     "dt",     "dd",    "title",
    "address", "details",  "summary", "body",       "html",   "head",
};

const Converter = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    full: bool = false,
    pre: u32 = 0,
    lists: u32 = 0,
    /// Output offset where the open link's text starts, and its href.
    link_start: ?usize = null,
    link_href: std.ArrayList(u8) = .empty,
    link_safe: bool = false,

    fn deinit(c: *Converter) void {
        c.out.deinit(c.gpa);
        c.link_href.deinit(c.gpa);
    }

    fn put(c: *Converter, bytes: []const u8) !void {
        if (c.full) return;
        if (c.out.items.len + bytes.len > max_output_bytes) {
            c.full = true;
            return;
        }
        try c.out.appendSlice(c.gpa, bytes);
    }

    fn lastByte(c: *const Converter) ?u8 {
        return if (c.out.items.len == 0) null else c.out.items[c.out.items.len - 1];
    }

    fn trimTrailingSpaces(c: *Converter) void {
        while (c.lastByte()) |b| {
            if (b != ' ') break;
            c.out.items.len -= 1;
        }
    }

    /// Ends the current line unless the output is empty or already at a line start.
    fn newline(c: *Converter) !void {
        c.trimTrailingSpaces();
        const last = c.lastByte() orelse return;
        if (last != '\n') try c.put("\n");
    }

    /// Leaves one blank line before what follows (none at the very start).
    fn blankLine(c: *Converter) !void {
        try c.newline();
        const n = c.out.items.len;
        if (n == 0) return;
        if (n >= 2 and c.out.items[n - 2] == '\n') return;
        try c.put("\n");
    }

    /// Text outside `pre`: whitespace runs become one space, none at a line start.
    fn text(c: *Converter, bytes: []const u8) !void {
        if (c.pre > 0) return c.put(bytes);
        for (bytes) |b| {
            if (std.ascii.isWhitespace(b)) {
                const last = c.lastByte() orelse continue;
                if (last == ' ' or last == '\n') continue;
                try c.put(" ");
            } else try c.put(&.{b});
        }
    }

    fn openLink(c: *Converter, href: []const u8) !void {
        try c.closeLink();
        c.link_href.clearRetainingCapacity();
        c.link_safe = safeHref(href);
        if (c.link_safe) try appendHref(c.gpa, &c.link_href, href);
        c.link_start = c.out.items.len;
    }

    fn closeLink(c: *Converter) !void {
        const start = c.link_start orelse return;
        c.link_start = null;
        if (!c.link_safe or c.full or start > c.out.items.len) return;
        const label = std.mem.trim(u8, c.out.items[start..], " \n");
        if (label.len == 0) return;
        if (c.out.items.len + 3 + c.link_href.items.len > max_output_bytes) {
            c.full = true;
            return;
        }
        c.trimTrailingSpaces();
        try c.out.insert(c.gpa, start, '[');
        try c.out.appendSlice(c.gpa, "](");
        try c.out.appendSlice(c.gpa, c.link_href.items);
        try c.out.append(c.gpa, ')');
    }

    fn tag(c: *Converter, t: Tag, html: []const u8) !void {
        const name = t.name;
        if (eq(name, "br")) return c.newline();
        if (eq(name, "hr")) {
            if (t.closing) return;
            try c.blankLine();
            try c.put("---");
            return c.blankLine();
        }
        if (name.len == 2 and (name[0] == 'h' or name[0] == 'H') and name[1] >= '1' and name[1] <= '6') {
            try c.blankLine();
            if (!t.closing) {
                const hashes = "######";
                try c.put(hashes[0 .. name[1] - '0']);
                try c.put(" ");
            }
            return;
        }
        if (eq(name, "a")) {
            if (t.closing) return c.closeLink();
            const href = t.attr(html, "href") orelse return c.closeLink();
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(c.gpa);
            try decodeInto(c.gpa, &buf, href);
            return c.openLink(buf.items);
        }
        if (eq(name, "pre")) {
            if (t.closing) {
                if (c.pre == 0) return;
                c.pre -= 1;
                if (c.pre > 0) return;
                try c.newline();
                try c.put("```");
                return c.blankLine();
            }
            c.pre +|= 1;
            if (c.pre > max_depth) c.pre = max_depth;
            if (c.pre > 1) return;
            try c.blankLine();
            return c.put("```\n");
        }
        if (eq(name, "code") or eq(name, "kbd") or eq(name, "samp")) {
            if (c.pre == 0) try c.put("`");
            return;
        }
        if (eq(name, "ul") or eq(name, "ol")) {
            if (t.closing) {
                c.lists -|= 1;
            } else if (c.lists < max_depth) c.lists += 1;
            return c.blankLine();
        }
        if (eq(name, "li")) {
            try c.newline();
            if (t.closing) return;
            var i: u32 = 1;
            while (i < @min(c.lists, max_indent)) : (i += 1) try c.put("  ");
            return c.put("- ");
        }
        if (eq(name, "tr")) return c.newline();
        if (eq(name, "td") or eq(name, "th")) {
            if (t.closing) try c.put(" ");
            return;
        }
        for (blocks) |b| if (eq(name, b)) return c.blankLine();
    }
};

fn skippedName(name: []const u8) ?[]const u8 {
    for (skipped) |s| if (eq(name, s)) return s;
    return null;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// False for hrefs a viewer would run or that carry inline payloads.
fn safeHref(href: []const u8) bool {
    var scheme: [16]u8 = undefined;
    var n: usize = 0;
    for (href) |b| {
        // Browsers ignore ASCII whitespace and control bytes inside a scheme.
        if (b <= ' ') continue;
        if (b == ':') break;
        if (n == scheme.len) return true;
        scheme[n] = std.ascii.toLower(b);
        n += 1;
    } else return true;
    const s = scheme[0..n];
    return !(eq(s, "javascript") or eq(s, "vbscript") or eq(s, "data"));
}

/// Appends `href` with whitespace, control bytes, `<`, `>`, `(`, `)` percent-encoded so it
/// cannot end the markdown link early or spell a tag.
fn appendHref(gpa: std.mem.Allocator, out: *std.ArrayList(u8), href: []const u8) !void {
    const trimmed = std.mem.trim(u8, href, " \t\r\n\x0c");
    for (trimmed) |b| switch (b) {
        0...' ', '<', '>', '(', ')', 0x7f => {
            var buf: [3]u8 = undefined;
            try out.appendSlice(gpa, std.fmt.bufPrint(&buf, "%{X:0>2}", .{b}) catch unreachable);
        },
        else => try out.append(gpa, b),
    };
}

/// One tag's name and the raw bytes of its attributes.
const Tag = struct {
    name: []const u8,
    closing: bool,
    attrs_start: usize,
    attrs_end: usize,

    /// The raw (undecoded) value of attribute `want`, or null.
    fn attr(t: Tag, html: []const u8, want: []const u8) ?[]const u8 {
        var i = t.attrs_start;
        const end = t.attrs_end;
        while (i < end) {
            while (i < end and (std.ascii.isWhitespace(html[i]) or html[i] == '/')) i += 1;
            const name_start = i;
            while (i < end and !std.ascii.isWhitespace(html[i]) and html[i] != '=' and html[i] != '/') i += 1;
            const name = html[name_start..i];
            while (i < end and std.ascii.isWhitespace(html[i])) i += 1;
            var value: []const u8 = "";
            if (i < end and html[i] == '=') {
                i += 1;
                while (i < end and std.ascii.isWhitespace(html[i])) i += 1;
                if (i < end and (html[i] == '"' or html[i] == '\'')) {
                    const q = html[i];
                    const vs = i + 1;
                    i = std.mem.indexOfScalarPos(u8, html[0..end], vs, q) orelse end;
                    value = html[vs..i];
                    if (i < end) i += 1;
                } else {
                    const vs = i;
                    while (i < end and !std.ascii.isWhitespace(html[i])) i += 1;
                    value = html[vs..i];
                }
            }
            if (name.len == 0 and i == name_start) i += 1; // always advance
            if (name.len > 0 and eq(name, want)) return value;
        }
        return null;
    }
};

/// Scans the tag that starts at `html[lt] == '<'`. Returns null when the bytes are not a
/// tag (then `<` is text). `end` is the index just past `>`.
fn scanTag(html: []const u8, lt: usize) ?struct { tag: Tag, end: usize, terminated: bool } {
    var i = lt + 1;
    const closing = i < html.len and html[i] == '/';
    if (closing) i += 1;
    if (i >= html.len or !std.ascii.isAlphabetic(html[i])) return null;
    const name_start = i;
    while (i < html.len and (std.ascii.isAlphanumeric(html[i]) or html[i] == '-' or html[i] == ':')) i += 1;
    const name_end = i;
    // Find the closing `>`, skipping quoted attribute values.
    var quote: ?u8 = null;
    while (i < html.len) : (i += 1) {
        const b = html[i];
        if (quote) |q| {
            if (b == q) quote = null;
        } else if (b == '"' or b == '\'') {
            quote = b;
        } else if (b == '>') break;
    }
    const attrs_end = @min(i, html.len);
    return .{
        .tag = .{ .name = html[name_start..name_end], .closing = closing, .attrs_start = name_end, .attrs_end = attrs_end },
        .end = if (i < html.len) i + 1 else html.len,
        .terminated = i < html.len,
    };
}

/// Index just past the end of raw-text element `name` whose content starts at `from`
/// (`</name` followed by a non-name byte, then `>`), or `html.len`.
fn skipElement(html: []const u8, from: usize, name: []const u8) usize {
    var i = from;
    while (std.mem.indexOfPos(u8, html, i, "</")) |at| {
        const n = at + 2;
        if (n + name.len <= html.len and eq(html[n .. n + name.len], name) and
            (n + name.len == html.len or !std.ascii.isAlphanumeric(html[n + name.len])))
        {
            const gt = std.mem.indexOfScalarPos(u8, html, n + name.len, '>') orelse return html.len;
            return gt + 1;
        }
        i = at + 2;
    }
    return html.len;
}

/// Decodes the entity at `html[amp] == '&'` into `buf`. Returns the bytes and the length
/// consumed, or null when it is not a known entity (then `&` is text).
fn entity(html: []const u8, amp: usize, buf: *[4]u8) ?struct { bytes: []const u8, len: usize } {
    const limit = @min(html.len, amp + max_entity_len);
    const semi = std.mem.indexOfScalarPos(u8, html[0..limit], amp + 1, ';') orelse return null;
    const body = html[amp + 1 .. semi];
    const len = semi + 1 - amp;
    const named = [_]struct { []const u8, []const u8 }{
        .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" }, .{ "nbsp", " " },
    };
    for (named) |e| if (std.mem.eql(u8, body, e[0])) return .{ .bytes = e[1], .len = len };
    if (body.len < 2 or body[0] != '#') return null;
    const hex = body[1] == 'x' or body[1] == 'X';
    const digits = if (hex) body[2..] else body[1..];
    if (digits.len == 0) return null;
    const cp = std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch |e| switch (e) {
        error.Overflow => 0xFFFD,
        error.InvalidCharacter => return null,
    };
    const valid: u21 = if (cp == 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) 0xFFFD else @intCast(cp);
    const n = std.unicode.utf8Encode(valid, buf) catch unreachable;
    return .{ .bytes = buf[0..n], .len = len };
}

/// Appends `raw` with entities decoded.
fn decodeInto(gpa: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            var buf: [4]u8 = undefined;
            if (entity(raw, i, &buf)) |e| {
                try out.appendSlice(gpa, e.bytes);
                i += e.len;
                continue;
            }
        }
        try out.append(gpa, raw[i]);
        i += 1;
    }
}

/// Converts `html` to markdown. The caller frees the result with `gpa`.
pub fn convert(gpa: std.mem.Allocator, html: []const u8) ![]u8 {
    var c: Converter = .{ .gpa = gpa };
    defer c.deinit();
    var i: usize = 0;
    while (i < html.len and !c.full) {
        const b = html[i];
        if (b == '<') {
            if (std.mem.startsWith(u8, html[i..], "<!--")) {
                const close = std.mem.indexOfPos(u8, html, i + 4, "-->") orelse break;
                i = close + 3;
                continue;
            }
            if (i + 1 < html.len and (html[i + 1] == '!' or html[i + 1] == '?')) {
                i = if (std.mem.indexOfScalarPos(u8, html, i + 1, '>')) |gt| gt + 1 else html.len;
                continue;
            }
            const scanned = scanTag(html, i) orelse {
                try c.text("<");
                i += 1;
                continue;
            };
            if (!scanned.terminated) break;
            i = scanned.end;
            const t = scanned.tag;
            const self_closing = html[scanned.end - 2] == '/';
            if (!t.closing) if (skippedName(t.name)) |name| {
                if (!self_closing) i = skipElement(html, i, name);
                continue;
            };
            try c.tag(t, html);
            continue;
        }
        if (b == '&') {
            var buf: [4]u8 = undefined;
            if (entity(html, i, &buf)) |e| {
                try c.text(e.bytes);
                i += e.len;
                continue;
            }
        }
        // Copy the run of plain text up to the next markup byte.
        const next = std.mem.indexOfAnyPos(u8, html, i + 1, "<&") orelse html.len;
        try c.text(html[i..next]);
        i = next;
    }
    try c.closeLink();
    return finish(gpa, c.out.items, c.full);
}

/// Strips trailing spaces per line, collapses blank-line runs to one, drops leading and
/// trailing blank lines, defuses `<script`, and ends with one newline.
fn finish(gpa: std.mem.Allocator, raw: []const u8, truncated: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len + 64);
    var blank_pending = false;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, " \t\r");
        if (line.len == 0) {
            blank_pending = out.items.len > 0;
            continue;
        }
        if (blank_pending) try out.append(gpa, '\n');
        blank_pending = false;
        var i: usize = 0;
        while (i < line.len) {
            if (line[i] == '<' and i + 7 <= line.len and eq(line[i + 1 .. i + 7], "script")) {
                try out.appendSlice(gpa, "&lt;");
                i += 1;
                continue;
            }
            try out.append(gpa, line[i]);
            i += 1;
        }
        try out.append(gpa, '\n');
    }
    if (truncated) try out.appendSlice(gpa, truncated_notice[1..]);
    return out.toOwnedSlice(gpa);
}

test "converts common HTML to markdown" {
    const gpa = std.testing.allocator;
    const out = try convert(gpa, "<html><head><style>x{}</style></head><body><h2>Title</h2><p>A &amp; <a href=\"/u\">link</a></p><ul><li>one</li></ul><script>bad()</script></body></html>");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("## Title\n\nA & [link](/u)\n\n- one\n", out);
}

fn expectConverts(html: []const u8, want: []const u8) !void {
    const out = try convert(std.testing.allocator, html);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(want, out);
}

test "entities, numeric references and invalid code points" {
    try expectConverts("&lt;b&gt; &quot;q&quot; &#39;s&#39; &#65;&#x42;&#X43; a&nbsp;b", "<b> \"q\" 's' ABC a b\n");
    try expectConverts("&#999999999;&#0;&#xD800;", "\u{fffd}\u{fffd}\u{fffd}\n");
    try expectConverts("&bogus; & &#; &#x; AT&T", "&bogus; & &#; &#x; AT&T\n");
}

test "dropped elements, comments, and unterminated markup" {
    try expectConverts("a<script type=x>if (a<b) {}</script >b<style>p{}</STYLE>c<noscript>n</noscript>d<svg><text>t</text></svg>e", "abcde\n");
    try expectConverts("x<!-- <p>hidden</p> -->y<!DOCTYPE html>z", "xyz\n");
    try expectConverts("keep<!-- never closed", "keep\n");
    try expectConverts("keep<div class=\"never closed", "keep\n");
    try expectConverts("keep<script>never closed", "keep\n");
    try expectConverts("a < b and 1<2", "a < b and 1<2\n");
}

test "links: relative, unsafe schemes, quoting, empty text" {
    try expectConverts("<a href='https://x.dev/a b?q=(1)'>go</a>", "[go](https://x.dev/a%20b?q=%281%29)\n");
    try expectConverts("<a href=\"javascript:alert(1)\">click</a>", "click\n");
    try expectConverts("<a href=\" Java&#x0A;Script:alert(1)\">click</a>", "click\n");
    try expectConverts("<a href=\"data:text/html,x\">d</a>", "d\n");
    try expectConverts("<a href=\"/x\"></a>after", "after\n");
    try expectConverts("<a title=\"a>b\" href=/u>t</a>", "[t](/u)\n");
    try expectConverts("<a href=/one>1<a href=/two>2</a>", "[1](/one)[2](/two)\n");
}

test "headings, lists, pre, code, br, tables" {
    try expectConverts("<h1>A</h1><h6>F</h6>", "# A\n\n###### F\n");
    try expectConverts("<ul><li>a<ul><li>b</li></ul></li></ul>", "- a\n\n  - b\n");
    try expectConverts("<p>use <code>x()</code></p><pre><code>a  b\n  c</code></pre>", "use `x()`\n\n```\na  b\n  c\n```\n");
    try expectConverts("a<br>b<br/>c", "a\nb\nc\n");
    try expectConverts("<table><tr><td>1</td><td>2</td></tr><tr><td>3</td></tr></table>", "1 2\n3\n");
    try expectConverts("<p>a</p>\n\n\n<p>b</p>", "a\n\nb\n");
}

test "decoded text never spells <script" {
    try expectConverts("&lt;script&gt;x&lt;/script&gt; &lt;SCRIPT", "&lt;script>x</script> &lt;SCRIPT\n");
    try expectConverts("<<b></b>script", "&lt;script\n");
}

test "deep nesting and huge input stay bounded" {
    const gpa = std.testing.allocator;
    const deep = try gpa.alloc(u8, 4 * 100_000);
    defer gpa.free(deep);
    for (0..100_000) |k| @memcpy(deep[k * 4 ..][0..4], "<ul>");
    const a = try convert(gpa, deep);
    gpa.free(a);
    const big = try gpa.alloc(u8, max_output_bytes + 1000);
    defer gpa.free(big);
    @memset(big, 'x');
    const b = try convert(gpa, big);
    defer gpa.free(b);
    try std.testing.expect(b.len <= max_output_bytes + truncated_notice.len);
    try std.testing.expect(std.mem.endsWith(u8, b, "[converted text truncated at 2 MiB]\n"));
}

test "fuzz: html_to_markdown" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const n = smith.slice(&buf);
            const out = convert(std.testing.allocator, buf[0..n]) catch return;
            defer std.testing.allocator.free(out);
            try std.testing.expect(std.mem.indexOf(u8, out, "<script") == null);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "<p>x</p>", "<script>a</script>", "&#x41;&#999999999;" }) ++ @import("fuzz_corpus").html_to_markdown.*) });
}
