//! HTML to markdown for `web_fetch`. The input is untrusted bytes from the network, so
//! the converter is a single forward scan with no recursion: every loop advances the
//! cursor, nesting is tracked with saturating counters (`max_depth`), and the output
//! stops at `max_output_bytes`. Malformed markup never fails; it degrades to text.
//!
//! - `<script>`, `<style>`, `<noscript>`, `<svg>`, `<template>` and comments are dropped,
//!   content included. An unterminated tag or comment drops the rest of the input.
//! - `h1`-`h6` become `#` headings, `a[href]` becomes `[text](href)`. Fail closed: an
//!   href keeps its link only when it is relative or its scheme is `http`, `https` or
//!   `mailto`, and everything before the first `:` (or `/`, `?`, `#`) is plain scheme
//!   characters, so `javascript&colon;`, `java&Tab;script:`, `%6Aavascript:` and the like
//!   keep only the link text.
//! - Block elements (`p`, `div`, `li`, `tr`, ...) and `br` become line breaks, `li`
//!   becomes `- `, `pre` becomes a fenced block and inline `code` a code span.
//! - Page text cannot form markdown or HTML syntax: as each byte is written, `<` becomes
//!   `&lt;`, `]`, backticks and `\` are backslash-escaped, and a `~` after `~` is
//!   escaped.
//! - Output is built from whole pieces (an escaped text byte, a marker, a code span, a
//!   fence, a link) and every piece is appended through `join`, which keeps the bytes
//!   on the two sides of each seam from fusing into another token (backtick runs, an
//!   escape, `![`, `](`, `<`, an entity).
//! - `pre` and inline `code` text is buffered and written inside a backtick fence or run
//!   longer than any backtick run in it, so code can never close its own fence or span.
//! - Entities `&amp; &lt; &gt; &quot; &#39; &apos; &nbsp; &#NNN; &#xHH;` are decoded;
//!   an invalid code point becomes U+FFFD.
//! - Runs of blank lines collapse to one. The output never spells `<script` (any case,
//!   code included): it is written `&lt;script`.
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

/// Where text goes: plain text, an inline code span, or a `pre` block. Code text is
/// buffered and written whole when the span or block ends, delimited by a backtick run
/// longer than any inside it, so code content can never close its own span or fence.
const CodeKind = enum { none, inline_code, pre };

/// Output is append-only. Text inside an `<a>` goes to `link_buf` instead of `out` and
/// is flattened to inline content (blocks become spaces, `pre` an inline code span);
/// when the link closes, `[text](href)` (or the bare text, for an unsafe or empty link)
/// is appended to `out` in one piece.
///
/// Every byte enters `out` or `link_buf` through `join`, one whole piece at a time (an
/// escaped text byte, a marker, a code span, a fence, a link, a link label), and `join`
/// keeps the bytes on the two sides of each seam from fusing into another token.
const Converter = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    full: bool = false,
    lists: u32 = 0,
    /// Set while an `<a href>` is open: its text is in `link_buf`.
    in_link: bool = false,
    link_buf: std.ArrayList(u8) = .empty,
    link_href: std.ArrayList(u8) = .empty,
    link_safe: bool = false,
    code: CodeKind = .none,
    /// `pre` nesting (saturating at `max_depth`); also counts a `pre` flattened to an
    /// inline span inside a link.
    pre_depth: u32 = 0,
    code_buf: std.ArrayList(u8) = .empty,
    /// Scratch space where a code span, fence or link is assembled before it is joined.
    piece: std.ArrayList(u8) = .empty,

    fn deinit(c: *Converter) void {
        c.out.deinit(c.gpa);
        c.link_buf.deinit(c.gpa);
        c.link_href.deinit(c.gpa);
        c.code_buf.deinit(c.gpa);
        c.piece.deinit(c.gpa);
    }

    /// Where plain text and markup go now.
    fn sink(c: *Converter) *std.ArrayList(u8) {
        return if (c.in_link) &c.link_buf else &c.out;
    }

    fn room(c: *Converter, n: usize) bool {
        if (c.full) return false;
        const used = c.out.items.len + c.link_buf.items.len + c.link_href.items.len + c.code_buf.items.len;
        if (used + n > max_output_bytes) {
            c.full = true;
            return false;
        }
        return true;
    }

    /// Joins one whole piece to the current sink, or drops it (and everything after)
    /// once the output cap is reached, so a piece is never cut short.
    fn put(c: *Converter, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        if (!c.room(bytes.len + 1)) return;
        try join(c.gpa, c.sink(), bytes);
    }

    fn putCode(c: *Converter, b: u8) !void {
        if (!c.room(1)) return;
        try c.code_buf.append(c.gpa, b);
    }

    fn lastByte(c: *Converter) ?u8 {
        const items = c.sink().items;
        return if (items.len == 0) null else items[items.len - 1];
    }

    fn trimTrailingSpaces(c: *Converter) void {
        const buf = c.sink();
        while (buf.items.len > 0 and buf.items[buf.items.len - 1] == ' ') buf.items.len -= 1;
    }

    /// A word break inside a link, where blocks are flattened.
    fn space(c: *Converter) !void {
        const last = c.lastByte() orelse return;
        if (last != ' ') try c.put(" ");
    }

    /// Ends the current line unless the output is empty or already at a line start.
    fn newline(c: *Converter) !void {
        if (c.in_link) return c.space();
        c.trimTrailingSpaces();
        const last = c.lastByte() orelse return;
        if (last != '\n') try c.put("\n");
    }

    /// Leaves one blank line before what follows (none at the very start).
    fn blankLine(c: *Converter) !void {
        if (c.in_link) return c.space();
        try c.newline();
        const n = c.out.items.len;
        if (n == 0) return;
        if (n >= 2 and c.out.items[n - 2] == '\n') return;
        try c.put("\n");
    }

    /// Page text. Outside code, whitespace runs become one space (none at a line start)
    /// and markdown syntax is escaped byte by byte as it is written (`escapeText`).
    fn text(c: *Converter, bytes: []const u8) !void {
        for (bytes) |b| switch (c.code) {
            .pre => try c.putCode(b),
            .inline_code => try c.putCode(if (std.ascii.isWhitespace(b)) ' ' else b),
            .none => if (std.ascii.isWhitespace(b)) {
                const last = c.lastByte() orelse continue;
                if (last == ' ' or last == '\n') continue;
                try c.put(" ");
            } else try c.escapeText(b),
        };
    }

    /// Writes one byte of page text so that it cannot start markdown or HTML syntax:
    /// `<` (tags, comments, autolinks) is always `&lt;`; `]` (links, reference
    /// definitions), backticks (code) and `\` are backslash-escaped; `~` after `~` is
    /// escaped so no tilde fence forms. Each byte is its own piece, so `join` also
    /// guards the seam between it and what came before (`&` + a name, `!` + `[`).
    fn escapeText(c: *Converter, b: u8) !void {
        switch (b) {
            '<' => try c.put("&lt;"),
            ']', '`', '\\' => try c.put(&.{ '\\', b }),
            '~' => try c.put(if (c.lastByte() == '~') "\\~" else "~"),
            else => try c.put(&.{b}),
        }
    }

    fn openLink(c: *Converter, href: []const u8) !void {
        try c.closeLink();
        c.link_href.clearRetainingCapacity();
        c.link_safe = safeHref(href);
        if (c.link_safe) try appendHref(c.gpa, &c.link_href, href);
        c.link_buf.clearRetainingCapacity();
        c.in_link = true;
    }

    /// Joins the buffered link to `out` as one piece: `[text](href)` when the href is
    /// safe and the text not empty, else the text alone (already escaped).
    fn closeLink(c: *Converter) !void {
        if (!c.in_link) return;
        if (c.code != .none) try c.endCode(); // a span opened in the link ends with it
        c.in_link = false;
        defer c.link_buf.clearRetainingCapacity();
        const label = std.mem.trim(u8, c.link_buf.items, " ");
        if (label.len == 0) return;
        const last = if (c.out.items.len == 0) null else c.out.items[c.out.items.len - 1];
        if (last != null and last != ' ' and last != '\n' and c.link_buf.items[0] == ' ') try c.put(" ");
        if (c.link_safe) {
            c.piece.clearRetainingCapacity();
            try c.piece.append(c.gpa, '[');
            try join(c.gpa, &c.piece, label);
            try join(c.gpa, &c.piece, "](");
            try c.piece.appendSlice(c.gpa, c.link_href.items); // only `hrefSafe` bytes
            try c.piece.append(c.gpa, ')');
            try c.put(c.piece.items);
        } else try c.put(label);
        if (c.link_buf.items[c.link_buf.items.len - 1] == ' ') try c.put(" ");
    }

    /// One more than the longest backtick run in `bytes`, at least `min`.
    fn fenceLen(bytes: []const u8, min: usize) usize {
        var longest: usize = 0;
        var run: usize = 0;
        for (bytes) |b| {
            run = if (b == '`') run + 1 else 0;
            longest = @max(longest, run);
        }
        return @max(min, longest + 1);
    }

    fn pieceBackticks(c: *Converter, n: usize) !void {
        try c.piece.appendNTimes(c.gpa, '`', n);
    }

    /// Joins the buffered code span or block to the current sink as one piece and
    /// returns to text.
    fn endCode(c: *Converter) !void {
        const kind = c.code;
        c.code = .none;
        c.pre_depth = 0;
        defer c.code_buf.clearRetainingCapacity();
        const body = c.code_buf.items;
        c.piece.clearRetainingCapacity();
        switch (kind) {
            .none => {},
            .inline_code => {
                // Spans never hold a line break: inside a link, a flattened `pre`
                // arrives here with its newlines.
                for (body) |*b| if (b.* == '\n' or b.* == '\r') {
                    b.* = ' ';
                };
                if (std.mem.trim(u8, body, " ").len == 0) return;
                const n = fenceLen(body, 1);
                const pad = body[0] == '`' or body[body.len - 1] == '`';
                try c.pieceBackticks(n);
                if (pad) try c.piece.append(c.gpa, ' ');
                try c.piece.appendSlice(c.gpa, body);
                if (pad) try c.piece.append(c.gpa, ' ');
                try c.pieceBackticks(n);
                c.code_buf.clearRetainingCapacity(); // copied: do not count it twice
                try c.put(c.piece.items);
            },
            .pre => {
                std.debug.assert(!c.in_link);
                const trimmed = std.mem.trim(u8, body, "\n");
                if (trimmed.len == 0) return;
                const n = fenceLen(trimmed, 3);
                try c.pieceBackticks(n);
                try c.piece.append(c.gpa, '\n');
                try c.piece.appendSlice(c.gpa, trimmed);
                try c.piece.append(c.gpa, '\n');
                try c.pieceBackticks(n);
                c.code_buf.clearRetainingCapacity(); // copied: do not count it twice
                try c.blankLine();
                try c.put(c.piece.items);
                try c.blankLine();
            },
        }
    }

    fn isHeading(name: []const u8) bool {
        return name.len == 2 and (name[0] == 'h' or name[0] == 'H') and name[1] >= '1' and name[1] <= '6';
    }

    fn isCodeTag(name: []const u8) bool {
        return eq(name, "code") or eq(name, "kbd") or eq(name, "samp");
    }

    /// Tags that end an open inline code span before taking effect.
    fn isStructural(name: []const u8) bool {
        if (isHeading(name) or eq(name, "br") or eq(name, "hr") or eq(name, "pre") or eq(name, "li") or
            eq(name, "tr") or eq(name, "td") or eq(name, "th")) return true;
        for (blocks) |b| if (eq(name, b)) return true;
        return false;
    }

    fn tag(c: *Converter, t: Tag, html: []const u8) !void {
        const name = t.name;
        switch (c.code) {
            .pre => {
                if (eq(name, "pre")) {
                    if (!t.closing) {
                        if (c.pre_depth < max_depth) c.pre_depth += 1;
                        return;
                    }
                    c.pre_depth -|= 1;
                    if (c.pre_depth == 0) try c.endCode();
                } else if (eq(name, "br")) try c.putCode('\n');
                return; // other markup inside pre is dropped; its text is kept
            },
            .inline_code => {
                if (c.pre_depth > 0) {
                    // A `pre` flattened inside a link: only its own tags matter.
                    if (eq(name, "pre")) {
                        if (!t.closing) {
                            if (c.pre_depth < max_depth) c.pre_depth += 1;
                            return;
                        }
                        c.pre_depth -|= 1;
                        if (c.pre_depth == 0) try c.endCode();
                    } else if (eq(name, "br")) try c.putCode(' ');
                    return;
                }
                if (isCodeTag(name) and t.closing) return c.endCode();
                if (!isStructural(name)) return;
                try c.endCode();
            },
            .none => {},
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
            if (t.closing) return;
            // Inside a link a block cannot appear: the `pre` becomes an inline span.
            c.code = if (c.in_link) .inline_code else .pre;
            c.pre_depth = 1;
            return;
        }
        if (isCodeTag(name)) {
            if (!t.closing) c.code = .inline_code;
            return;
        }
        if (c.in_link) {
            // Everything else structural is a word break inside link text.
            if (isStructural(name) or eq(name, "ul") or eq(name, "ol")) try c.space();
            return;
        }
        if (eq(name, "br")) return c.newline();
        if (eq(name, "hr")) {
            if (t.closing) return;
            try c.blankLine();
            try c.put("---");
            return c.blankLine();
        }
        if (isHeading(name)) {
            try c.blankLine();
            if (!t.closing) {
                const hashes = "######";
                try c.put(hashes[0 .. name[1] - '0']);
                try c.put(" ");
            }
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

/// The one way bytes are appended to `out` or `link_buf` (and the parts of a link to
/// each other): appends `piece` to `dst` so that the bytes on the two sides of the seam
/// cannot fuse into a token neither side meant. "Live" means not consumed by a
/// backslash escape. Adds at most one byte.
/// - a live `\` at the end would escape the piece's first byte: it is escaped (`\\`);
/// - a live `&` before `[A-Za-z#]` would start an entity: a `\` goes before the `&`
///   (the one byte ever inserted behind the end, and only into plain text);
/// - a backtick run meeting a backtick run would merge into one longer run and re-pair
///   code spans; a live `!` before `[` would make an image; a live `]` before `(`, `[`
///   or `:` would close a link or definition; a live `<` would open a tag or autolink;
///   a live `~` meeting `~` could grow a tilde fence: each gets a separating space.
fn join(gpa: std.mem.Allocator, dst: *std.ArrayList(u8), piece: []const u8) !void {
    if (piece.len == 0) return;
    const len = dst.items.len;
    if (len > 0) {
        const last = dst.items[len - 1];
        const head = piece[0];
        var backslashes: usize = 0;
        while (backslashes < len - 1 and dst.items[len - 2 - backslashes] == '\\') backslashes += 1;
        // `last` itself is live when an even number of backslashes precede it.
        const live = backslashes % 2 == 0;
        if (last == '\\' and live) {
            try dst.append(gpa, '\\');
        } else if (last == '&' and live and (std.ascii.isAlphabetic(head) or head == '#')) {
            try dst.insert(gpa, len - 1, '\\');
        } else if ((last == '`' and head == '`') or
            (live and ((last == '!' and head == '[') or
                (last == ']' and (head == '(' or head == '[' or head == ':')) or
                last == '<' or
                (last == '~' and head == '~'))))
        {
            try dst.append(gpa, ' ');
        }
    }
    try dst.appendSlice(gpa, piece);
}

fn skippedName(name: []const u8) ?[]const u8 {
    for (skipped) |s| if (eq(name, s)) return s;
    return null;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// False for hrefs a viewer would run or that carry inline payloads.
/// Schemes a link may keep; anything else (and any doubt) keeps only the text.
pub const allowed_schemes = [_][]const u8{ "http", "https", "mailto" };

/// True for a relative href or one with an allowed scheme. Fails closed: before the first
/// `:`, `/`, `?` or `#` only scheme characters may appear (whitespace and control bytes,
/// which browsers drop there, are skipped), so an entity or percent escape that a
/// markdown renderer would decode into a scheme makes the link unsafe.
fn safeHref(href: []const u8) bool {
    var scheme: [16]u8 = undefined;
    var n: usize = 0;
    for (href) |b| {
        if (b <= ' ' or b == 0x7f) continue;
        switch (b) {
            ':' => break,
            '/', '?', '#' => return true, // relative: no scheme
            'a'...'z', 'A'...'Z', '0'...'9', '+', '-', '.' => {
                if (n == scheme.len) return false;
                scheme[n] = std.ascii.toLower(b);
                n += 1;
            },
            else => return false,
        }
    } else return true; // no `:` at all: a relative path
    for (allowed_schemes) |a| if (std.mem.eql(u8, scheme[0..n], a)) return true;
    return false;
}

/// Bytes a link destination may hold as is: RFC 3986 unreserved and reserved characters
/// minus `(`, `)`, `'`, `[`, `]`. Everything else (`\`, backticks, `<`, `>`, parens,
/// quotes, whitespace, control bytes, non-ASCII) is percent-encoded, so a destination
/// never contains an escape, a code delimiter, a `)` or whitespace.
fn hrefSafe(b: u8) bool {
    return switch (b) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', ':', '/', '?', '#', '@', '!', '$', '&', '*', '+', ',', ';', '=', '%' => true,
        else => false,
    };
}

fn appendHref(gpa: std.mem.Allocator, out: *std.ArrayList(u8), href: []const u8) !void {
    const trimmed = std.mem.trim(u8, href, " \t\r\n\x0c");
    for (trimmed) |b| {
        if (hrefSafe(b)) {
            try out.append(gpa, b);
        } else {
            var buf: [3]u8 = undefined;
            try out.appendSlice(gpa, std.fmt.bufPrint(&buf, "%{X:0>2}", .{b}) catch unreachable);
        }
    }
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
    try c.endCode();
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
    try expectConverts("&quot;q&quot; &#39;s&#39; &#65;&#x42;&#X43; a&nbsp;b", "\"q\" 's' ABC a b\n");
    try expectConverts("&#999999999;&#0;&#xD800;", "\u{fffd}\u{fffd}\u{fffd}\n");
    // An `&` that could start an entity is escaped, so the text reads back as written.
    try expectConverts("&bogus; & &#; &#x; AT&T &amp;lt;", "\\&bogus; & \\&#; \\&#x; AT\\&T \\&lt;\n");
}

test "dropped elements, comments, and unterminated markup" {
    try expectConverts("a<script type=x>if (a<b) {}</script >b<style>p{}</STYLE>c<noscript>n</noscript>d<svg><text>t</text></svg>e", "abcde\n");
    try expectConverts("x<!-- <p>hidden</p> -->y<!DOCTYPE html>z", "xyz\n");
    try expectConverts("keep<!-- never closed", "keep\n");
    try expectConverts("keep<div class=\"never closed", "keep\n");
    try expectConverts("keep<script>never closed", "keep\n");
    try expectConverts("a < b and 1<2", "a &lt; b and 1&lt;2\n");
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

test "hrefs fail closed: only relative, http, https and mailto stay links" {
    for ([_][]const u8{
        "javascript&colon;alert(1)", "java&Tab;script:alert(1)", "JaVaScRiPt:alert(1)",
        "vbscript:msgbox(1)",        "data:text/html,x",         "\x01 javascript:x",
        "%6Aavascript:alert(1)",     "java\\script:x",           "ftp://example.com/",
        "x:y",                       "&#x6A;avascript:x",        "java&#9;script:x",
    }) |href| {
        const html = try std.fmt.allocPrint(std.testing.allocator, "<a href=\"{s}\">t</a>", .{href});
        defer std.testing.allocator.free(html);
        expectConverts(html, "t\n") catch |e| {
            std.debug.print("href={s}\n", .{href});
            return e;
        };
    }
    try expectConverts("<a href=\"/a:b\">t</a>", "[t](/a:b)\n");
    try expectConverts("<a href=\"?q=a:b#c:d\">t</a>", "[t](?q=a:b#c:d)\n");
    try expectConverts("<a href=\"page.html\">t</a>", "[t](page.html)\n");
    try expectConverts("<a href=\"HTTPS://x.dev/\">t</a>", "[t](HTTPS://x.dev/)\n");
    try expectConverts("<a href=\"mailto:a@b.dev\">t</a>", "[t](mailto:a@b.dev)\n");
}

test "page text cannot forge links, definitions, autolinks or tags" {
    try expectConverts("[x](javascript:alert(1))", "[x\\](javascript:alert(1))\n");
    try expectConverts("[x]: javascript:alert(1)", "[x\\]: javascript:alert(1)\n");
    try expectConverts("&lt;javascript:alert(1)&gt; &lt;img src=x&gt; a &lt; b", "&lt;javascript:alert(1)> &lt;img src=x> a &lt; b\n");
    try expectConverts("<pre>&lt;div&gt; [a](b)</pre>", "```\n<div> [a](b)\n```\n");
    try expectConverts("a`b ~~~ c\\d", "a\\`b ~\\~\\~ c\\\\d\n");
}

const round3_probes = [_][]const u8{
    "<a href=\"/x\"><pre>[c](javascript:alert(1))</pre></a>",
    "<p>a</p><a href=\"/x\"><pre>x\n\n&lt;img src=x onerror=alert(1)&gt;</pre></a>",
    "<p>a</p><a href=\"/x\"><pre>&lt;details open ontoggle=alert(1)&gt;</pre></a>",
    "<a href=\"/a\\\">x</a><code>q)</code> t <code>[c](javascript:alert(1))</code>",
    "<a href=\"/a\\\">x</a><code>q)</code> t <code>&lt;img src=x onerror=alert(1)&gt;</code>",
};

test "links hold inline content only; hrefs hold only safe bytes" {
    try expectConverts(round3_probes[0], "[`[c](javascript:alert(1))`](/x)\n");
    try expectConverts(round3_probes[1], "a\n\n[`x  <img src=x onerror=alert(1)>`](/x)\n");
    try expectConverts(round3_probes[2], "a\n\n[`<details open ontoggle=alert(1)>`](/x)\n");
    try expectConverts(round3_probes[3], "[x](/a%5C)`q)` t `[c](javascript:alert(1))`\n");
    try expectConverts(round3_probes[4], "[x](/a%5C)`q)` t `<img src=x onerror=alert(1)>`\n");
    for (round3_probes) |html| {
        const out = try convert(std.testing.allocator, html);
        defer std.testing.allocator.free(out);
        try expectLinkSchemesAllowed(out);
    }
    try expectConverts("<a href=\"/a b'c`d<e>(f)[g]\u{e9}\">t</a>", "[t](/a%20b%27c%60d%3Ce%3E%28f%29%5Bg%5D%C3%A9)\n");
    // Blocks inside a link are flattened; an unsafe or empty link leaves its text.
    try expectConverts("<a href=/u><h2>T</h2><p>a</p><ul><li>b</li></ul></a>", "[T a b](/u)\n");
    try expectConverts("<a href=\"javascript:x\"><pre>`</pre> y</a>", "`` ` `` y\n");
    try expectConverts("x!<a href=/u>img</a>", "x! [img](/u)\n");
    try expectConverts("a <a href=/u>b</a> c", "a [b](/u) c\n");
}

const round4_probes = [_][]const u8{
    "<code>a``b</code><a href=\"javascript:x\"><code>&lt;img src=x onerror=alert(1)&gt;</code></a>",
    "<code>a``b</code><a href=\"javascript:x\"><code>[c](javascript:alert(1))</code></a>",
    "<a href=\"javascript:x\"><code>a``b</code></a><a href=\"javascript:y\"><code>&lt;img src=x onerror=alert(1)&gt;</code></a>",
    "<code>a``b</code><a href=\"javascript:x\"><pre>&lt;img src=x onerror=alert(1)&gt;</pre></a>",
    "<a href=\"vbscript:x\"><code>`</code></a><code>&lt;img src=x&gt;</code>",
};

test "pieces from different buffers cannot fuse at the join" {
    try expectConverts(round4_probes[0], "```a``b``` `<img src=x onerror=alert(1)>`\n");
    try expectConverts(round4_probes[1], "```a``b``` `[c](javascript:alert(1))`\n");
    try expectConverts(round4_probes[2], "```a``b``` `<img src=x onerror=alert(1)>`\n");
    try expectConverts(round4_probes[3], "```a``b``` `<img src=x onerror=alert(1)>`\n");
    try expectConverts(round4_probes[4], "`` ` `` `<img src=x>`\n");
    for (round4_probes) |html| {
        const out = try convert(std.testing.allocator, html);
        defer std.testing.allocator.free(out);
        try expectLinkSchemesAllowed(out);
    }
    // Other joins: `!` + `[`, `~` + `~`, `&` + a name across an unsafe link.
    try expectConverts("!<a href=\"javascript:x\">[</a>", "! [\n");
    try expectConverts("<p>~<a href=\"javascript:x\">~</a><a href=\"javascript:y\">~</a>", "~ ~ ~\n");
    try expectConverts("AT&amp;<a href=\"javascript:x\">lt;</a>", "AT\\&lt;\n");
    try expectConverts("<a href=/u>`</a><code>x</code>", "[\\`](/u)`x`\n");
    // A fence after an unsafe link whose label ends in a span, and EOF flushes.
    try expectConverts("<a href=\"javascript:x\"><code>a</code></a><pre>b</pre>", "`a`\n\n```\nb\n```\n");
    try expectConverts("<code>a``b</code><a href=\"javascript:x\"><code>`c", "```a``b``` `` `c ``\n");
    try expectConverts("<code>a``b</code><a href=\"javascript:x\"><pre>`c", "```a``b``` `` `c ``\n");
    try expectConverts("<code>a``b</code><pre>`c", "```a``b```\n\n```\n`c\n```\n");
}

test "join keeps each seam from fusing" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "`a`", "`b`", "`a` `b`" }, // backtick runs stay apart
        .{ "\\`", "`b`", "\\` `b`" },
        .{ "a\\", "]", "a\\\\]" }, // a live backslash is escaped
        .{ "a\\\\", "]", "a\\\\]" }, // an escaped one is left alone
        .{ "&", "lt;", "\\&lt;" }, // no entity across the seam
        .{ "&", "#60;", "\\&#60;" },
        .{ "\\&", "lt;", "\\&lt;" },
        .{ "&", " x", "& x" },
        .{ "!", "[a](/u)", "! [a](/u)" }, // no image
        .{ "\\!", "[a](/u)", "\\![a](/u)" },
        .{ "x]", "(y)", "x] (y)" }, // no link or definition
        .{ "x]", ":y", "x] :y" },
        .{ "x]", "[y]", "x] [y]" },
        .{ "x\\]", "(y)", "x\\](y)" },
        .{ "<", "b>", "< b>" }, // no tag or autolink
        .{ "~", "~", "~ ~" }, // no tilde fence
        .{ "", "`a`", "`a`" },
    };
    for (cases) |case| {
        var dst: std.ArrayList(u8) = .empty;
        defer dst.deinit(gpa);
        try dst.appendSlice(gpa, case[0]);
        try join(gpa, &dst, case[1]);
        try std.testing.expectEqualStrings(case[2], dst.items);
    }
}

test "the property sees broken fences, unescaped destinations and multi-line link text" {
    try std.testing.expectError(error.RawHtml, expectLinkSchemesAllowed("[````\n<img src=x>\n````](/x)"));
    try std.testing.expectError(error.LinkTextSpansLines, expectLinkSchemesAllowed("[a\n\nb](/x)"));
    try std.testing.expectError(error.UnsafeDestination, expectLinkSchemesAllowed("[x](/a\\)`q)`"));
    try std.testing.expectError(error.UnclosedFence, expectLinkSchemesAllowed("```\nx\n``"));
    // A line-start span with a long run is not a fence (its info string has backticks).
    try expectLinkSchemesAllowed("``` a`` ```\n");
}

test "review probes: escapes never shift a link, code cannot leave its fence or span" {
    try expectConverts("[x]<a href=/safe>(javascript:alert(1))</a>", "[x\\][(javascript:alert(1))](/safe)\n");
    try expectConverts("&lt;<a href=/x>a</a>", "&lt;[a](/x)\n");
    try expectConverts("<pre>a\n```\n&lt;javascript:alert(1)&gt; &lt;img src=x onerror=alert(1)&gt;</pre>", "````\na\n```\n<javascript:alert(1)> <img src=x onerror=alert(1)>\n````\n");
    try expectConverts("&lt;!-- x &lt;?php &lt;/p", "&lt;!-- x &lt;?php &lt;/p\n");
    try expectConverts("<code>a`b</code> <code>`x</code> <code>&lt;b&gt;</code>", "``a`b`` `` `x `` `<b>`\n");
    try expectConverts("<code>``</code><code>a</code>", "``` `` ``` `a`\n");
    try expectConverts("<code>never closed<p>next", "`never closed`\n\nnext\n");
    // Link text is inline only: a `pre` inside a link becomes a code span.
    try expectConverts("<a href=/u>a <pre>x</pre></a>", "[a `x`](/u)\n");
    for ([_][]const u8{
        "[x]<a href=/safe>(javascript:alert(1))</a>",
        "<pre>a\n```\n&lt;javascript:alert(1)&gt; &lt;img src=x onerror=alert(1)&gt;</pre>",
        "&lt;!-- &lt;?x <code>``</code>`<pre>~~~\n&lt;b&gt;</pre>~~~ &lt;i&gt;",
        "re><code<pre>a\n```\n&lt;javascript:alert(1)&gt; &lt;img src=x onerror=alert(1)&gt;</pre><code>a`b</",
    }) |html| {
        const out = try convert(std.testing.allocator, html);
        defer std.testing.allocator.free(out);
        try expectLinkSchemesAllowed(out);
    }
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
    try expectConverts("&lt;script&gt;x&lt;/script&gt; &lt;SCRIPT", "&lt;script>x&lt;/script> &lt;SCRIPT\n");
    try expectConverts("<pre>&lt;script&gt;</pre>", "```\n&lt;script>\n```\n");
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

/// Walks `out` the way a CommonMark renderer would, but stricter wherever that only
/// means checking more:
/// - A fence is recognized only at a line start (0-3 spaces) and must be closed by a
///   run of the same character at least as long (`error.UnclosedFence`).
/// - An inline code span must close on the same line; otherwise its backticks are
///   literal and what follows is checked (a renderer would show more as code, never
///   less, so this cannot hide anything).
/// - Backslash escapes are skipped.
/// - Outside code: `<` before a letter, `/`, `!` or `?` is raw HTML (`error.RawHtml`).
/// - Every inline link `](` must have its `[` on the same line (no block construct
///   can begin inside link text: `error.LinkTextSpansLines`), and its destination up
///   to `)` may hold only `hrefSafe` bytes (`error.UnsafeDestination`) and a scheme in
///   `allowed_schemes` after entity and percent decoding (`error.UnsafeLinkScheme`).
fn expectLinkSchemesAllowed(out: []const u8) !void {
    var i: usize = 0;
    var line_start: usize = 0;
    while (i < out.len) {
        if (i == 0 or out[i - 1] == '\n') {
            line_start = i;
            if (fenceAt(out, i)) |f| {
                i = try skipFence(out, i, f);
                continue;
            }
        }
        const b = out[i];
        switch (b) {
            '\\' => i += 2,
            '`' => {
                const n = runLen(out, i, '`');
                const eol = std.mem.indexOfScalarPos(u8, out, i, '\n') orelse out.len;
                var j = i + n;
                i = while (std.mem.indexOfScalarPos(u8, out[0..eol], j, '`')) |k| {
                    const m = runLen(out[0..eol], k, '`');
                    if (m == n) break k + m;
                    j = k + m;
                } else i + n; // unmatched on this line: literal backticks
            },
            '<' => {
                if (i + 1 < out.len and (std.ascii.isAlphabetic(out[i + 1]) or std.mem.indexOfScalar(u8, "/!?", out[i + 1]) != null))
                    return error.RawHtml;
                i += 1;
            },
            ']' => {
                if (i + 1 < out.len and out[i + 1] == '(') {
                    if (std.mem.lastIndexOfScalar(u8, out[line_start..i], '[') == null) return error.LinkTextSpansLines;
                    try checkLinkDest(out, i + 2);
                }
                i += 1;
            },
            else => i += 1,
        }
    }
}

fn runLen(out: []const u8, at: usize, ch: u8) usize {
    var n: usize = 0;
    while (at + n < out.len and out[at + n] == ch) n += 1;
    return n;
}

const Fence = struct { ch: u8, len: usize };

/// A fence opening at line start `at` (up to three spaces of indent).
fn fenceAt(out: []const u8, at: usize) ?Fence {
    var i = at;
    while (i < out.len and i - at < 3 and out[i] == ' ') i += 1;
    if (i >= out.len or (out[i] != '`' and out[i] != '~')) return null;
    const n = runLen(out, i, out[i]);
    if (n < 3) return null;
    // CommonMark: a backtick fence's info string has no backticks (else it is a span).
    const eol = std.mem.indexOfScalarPos(u8, out, i, '\n') orelse out.len;
    if (out[i] == '`' and std.mem.indexOfScalar(u8, out[i + n .. eol], '`') != null) return null;
    return .{ .ch = out[i], .len = n };
}

/// Index just past the line that closes fence `f` opened at `at`.
fn skipFence(out: []const u8, at: usize, f: Fence) !usize {
    var line = (std.mem.indexOfScalarPos(u8, out, at, '\n') orelse return error.UnclosedFence) + 1;
    while (line < out.len) {
        const end = std.mem.indexOfScalarPos(u8, out, line, '\n') orelse out.len;
        var i = line;
        while (i < end and i - line < 3 and out[i] == ' ') i += 1;
        const n = runLen(out[0..end], i, f.ch);
        if (n >= f.len and std.mem.trim(u8, out[i + n .. end], " ").len == 0) return @min(end + 1, out.len);
        line = end + 1;
    }
    return error.UnclosedFence;
}

/// Fails when the link destination starting at `start` has a scheme outside
/// `allowed_schemes` once HTML entities (named, numeric) and percent escapes are decoded
/// and whitespace and control bytes dropped, the way a lenient renderer would read it.
fn checkLinkDest(out: []const u8, start: usize) !void {
    const end = std.mem.indexOfScalarPos(u8, out, start, ')') orelse out.len;
    for (out[start..end]) |b| if (!hrefSafe(b)) return error.UnsafeDestination;
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    var k = start;
    while (k < end and n < buf.len) {
        var b = out[k];
        k += 1;
        if (b == '&') {
            const semi = std.mem.indexOfScalarPos(u8, out[0..end], k, ';') orelse end;
            const name = out[k..semi];
            const named = [_]struct { []const u8, u8 }{ .{ "colon", ':' }, .{ "Tab", '\t' }, .{ "NewLine", '\n' }, .{ "amp", '&' }, .{ "sol", '/' } };
            for (named) |e| if (std.mem.eql(u8, name, e[0])) {
                b = e[1];
                k = semi + 1;
            };
            if (name.len > 1 and name[0] == '#') {
                const hex = name[1] == 'x' or name[1] == 'X';
                if (std.fmt.parseInt(u8, name[if (hex) 2 else 1..], if (hex) 16 else 10)) |v| {
                    b = v;
                    k = semi + 1;
                } else |_| {}
            }
        } else if (b == '%' and k + 2 <= end) {
            if (std.fmt.parseInt(u8, out[k .. k + 2], 16)) |v| {
                b = v;
                k += 2;
            } else |_| {}
        }
        if (b <= ' ' or b == 0x7f) continue;
        if (b == '/' or b == '?' or b == '#') return;
        if (b == ':') {
            const scheme = std.ascii.lowerString(&buf, buf[0..n]);
            for (allowed_schemes) |a| if (std.mem.eql(u8, scheme, a)) return;
            return error.UnsafeLinkScheme;
        }
        buf[n] = b;
        n += 1;
    }
}

test "expectLinkSchemesAllowed catches encoded schemes and raw HTML outside code" {
    try expectLinkSchemesAllowed("[a](/x) [b](https://x) \\](javascript:x) `[c](javascript:x) <b>`\n```\n<img>\n```\n&lt;b>");
    try std.testing.expectError(error.UnsafeLinkScheme, expectLinkSchemesAllowed("[x](javascript&colon;alert)"));
    try std.testing.expectError(error.UnsafeLinkScheme, expectLinkSchemesAllowed("[x](java&Tab;script:alert)"));
    try std.testing.expectError(error.UnsafeLinkScheme, expectLinkSchemesAllowed("[x](%6Aavascript:alert)"));
    try std.testing.expectError(error.UnsafeLinkScheme, expectLinkSchemesAllowed("[a\\\\](javascript:x)"));
    try std.testing.expectError(error.RawHtml, expectLinkSchemesAllowed("```\na\n```\n<img src=x>"));
    try std.testing.expectError(error.RawHtml, expectLinkSchemesAllowed("x <!-- y"));
    try std.testing.expectError(error.RawHtml, expectLinkSchemesAllowed("``a` <?php"));
}

test "fuzz: html_to_markdown" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const n = smith.slice(&buf);
            const out = convert(std.testing.allocator, buf[0..n]) catch return;
            defer std.testing.allocator.free(out);
            try std.testing.expect(std.mem.indexOf(u8, out, "<script") == null);
            try expectLinkSchemesAllowed(out);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "<p>x</p>", "<script>a</script>", "&#x41;&#999999999;" }) ++ @import("fuzz_corpus").html_to_markdown.*) });
}
