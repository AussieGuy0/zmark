//! Renders a parsed document back to CommonMark text.
//!
//! The output is normalized rather than a copy of the input: ATX headings
//! (setext only when a heading spans lines), fenced code blocks, `***`
//! thematic breaks, `*`/`**` emphasis and inline links, with backslash
//! escapes wherever a character could otherwise be read as markup. Parsing
//! the output again gives the same document.

const std = @import("std");
const Node = @import("node.zig").Node;
const NodeType = @import("node.zig").NodeType;

pub const Options = struct {
    /// The document was parsed with smart punctuation: also escape the
    /// quotes, dashes and periods that would otherwise be made smart again
    /// when the output is parsed.
    smart: bool = false,
};

pub const CommonMarkRenderer = struct {
    allocator: std.mem.Allocator,
    options: Options,
    out: std.ArrayList(u8) = .empty,
    // Where renderToWriter sends output as it goes
    sink: ?*std.Io.Writer = null,
    // What every line inside the current containers starts with: `> ` for
    // block quotes and spaces for list item content
    prefix: std.ArrayList(u8) = .empty,
    // Consecutive text nodes, escaped as one string so escaping can look
    // across node boundaries
    run: std.ArrayList(u8) = .empty,
    // The current line has been started (its prefix written)
    line_open: bool = false,
    // No content written yet on the current line, after its prefix and any
    // block markers
    at_content_start: bool = false,
    // Number of digits written at the start of the current line's content,
    // or null once anything else has been written (for `1.` markers)
    leading_digits: ?usize = null,
    // Write the first character of the next text as a character reference
    // (see isolateCloser)
    encode_next_char: bool = false,

    pub fn init(allocator: std.mem.Allocator, options: Options) CommonMarkRenderer {
        return .{ .allocator = allocator, .options = options };
    }

    pub fn deinit(self: *CommonMarkRenderer) void {
        self.out.deinit(self.allocator);
        self.prefix.deinit(self.allocator);
        self.run.deinit(self.allocator);
    }

    /// Renders the document and returns the text, owned by the caller.
    pub fn render(self: *CommonMarkRenderer, root: *Node) ![]u8 {
        try self.renderTree(root);
        return self.out.toOwnedSlice(self.allocator);
    }

    /// Renders to `writer` as it goes, without holding the whole output in
    /// memory. Doesn't flush `writer`.
    pub fn renderToWriter(self: *CommonMarkRenderer, root: *Node, writer: *std.Io.Writer) !void {
        self.sink = writer;
        defer self.sink = null;
        try self.renderTree(root);
        try writer.writeAll(self.out.items);
        self.out.clearRetainingCapacity();
    }

    // Output before the last few bytes is final (later writes only look
    // back at the end of the line so far), so it can go to the sink
    const keep_tail = 16;
    const flush_threshold = 1 << 16;

    fn maybeFlush(self: *CommonMarkRenderer) !void {
        const sink = self.sink orelse return;
        const len = self.out.items.len;
        if (len < flush_threshold) return;
        try sink.writeAll(self.out.items[0 .. len - keep_tail]);
        std.mem.copyForwards(u8, self.out.items[0..keep_tail], self.out.items[len - keep_tail ..]);
        self.out.shrinkRetainingCapacity(keep_tail);
    }

    fn renderTree(self: *CommonMarkRenderer, root: *Node) !void {
        // Iterative walk, so deeply nested documents can't overflow the stack
        var node = root;
        var entering = true;
        while (true) {
            if (entering) {
                if (node.type == .text) {
                    node = try self.textRun(node);
                } else if (try self.enter(node)) {
                    if (node.first_child) |child| {
                        node = child;
                        continue;
                    }
                    try self.exit(node);
                }
            } else {
                try self.exit(node);
            }

            try self.maybeFlush();

            if (node == root) break;
            if (node.next) |next| {
                node = next;
                entering = true;
            } else {
                node = node.parent.?;
                entering = false;
            }
        }

        if (self.out.items.len > 0 and self.out.items[self.out.items.len - 1] != '\n') {
            try self.out.append(self.allocator, '\n');
        }
    }

    // ---- Output primitives ----

    // Starts the current line if needed by writing the container prefix
    fn openLine(self: *CommonMarkRenderer) !void {
        if (self.line_open) return;
        try self.out.appendSlice(self.allocator, self.prefix.items);
        self.line_open = true;
        self.at_content_start = true;
        self.leading_digits = 0;
    }

    fn newline(self: *CommonMarkRenderer) !void {
        try self.out.append(self.allocator, '\n');
        self.line_open = false;
    }

    // Ends the current line, then writes a line with just the prefix
    // (without trailing spaces), which is blank inside list items and `>`
    // inside block quotes
    fn blankLine(self: *CommonMarkRenderer) !void {
        if (self.line_open) try self.newline();
        try self.out.appendSlice(self.allocator, std.mem.trimEnd(u8, self.prefix.items, " "));
        try self.newline();
    }

    // Writes markup that isn't line content (markers, delimiters)
    fn markup(self: *CommonMarkRenderer, s: []const u8) !void {
        try self.openLine();
        try self.out.appendSlice(self.allocator, s);
        self.at_content_start = false;
        self.leading_digits = null;
    }

    // Writes text as is, continuing each embedded line after the prefix
    fn verbatim(self: *CommonMarkRenderer, s: []const u8) !void {
        var lines = std.mem.splitScalar(u8, s, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) try self.newline();
            first = false;
            if (line.len > 0) try self.markup(line);
        }
    }

    // ---- Blocks ----

    fn isTightList(list: ?*Node) bool {
        const l = list orelse return false;
        return l.type == .list and l.blk().list_data != null and l.blk().list_data.?.tight;
    }

    // Separates a block from the block before it: a blank line, except
    // inside tight lists, where a blank line would make the list loose
    fn separate(self: *CommonMarkRenderer, node: *Node) !void {
        if (node.prev == null) return;
        const parent = node.parent.?;
        const tight = isTightList(parent) or (parent.type == .list_item and isTightList(parent.parent));
        if (tight) {
            if (self.line_open) try self.newline();
        } else {
            try self.blankLine();
        }
    }

    // List item marker, e.g. `-` or `12.`
    fn listMarker(node: *Node, buf: []u8) ![]const u8 {
        const data = node.parent.?.blk().list_data.?;
        if (data.type == .bullet) {
            buf[0] = data.bullet_char;
            return buf[0..1];
        }
        var number: u64 = data.start;
        var sib = node.prev;
        while (sib) |s| : (sib = s.prev) number += 1;
        return std.fmt.bufPrint(buf, "{d}{c}", .{ number, data.delimiter });
    }

    // Whether the line so far ends in a `*` list marker, on which `***`
    // would read as a thematic break instead
    fn afterStarMarker(self: *CommonMarkRenderer) bool {
        return std.mem.endsWith(u8, self.out.items, "* ") and self.line_open and
            self.at_content_start;
    }

    // A heading that spans lines can't be an ATX heading
    fn spansLines(heading: *Node) bool {
        var it = heading.descendants();
        while (it.next()) |d| {
            switch (d.type) {
                .softbreak, .linebreak => return true,
                .html_inline => if (std.mem.indexOfScalar(u8, d.literal orelse "", '\n') != null) return true,
                else => {},
            }
        }
        return false;
    }

    fn longestRun(s: []const u8, ch: u8) usize {
        var longest: usize = 0;
        var current: usize = 0;
        for (s) |c| {
            if (c == ch) {
                current += 1;
                longest = @max(longest, current);
            } else {
                current = 0;
            }
        }
        return longest;
    }

    fn codeBlock(self: *CommonMarkRenderer, node: *Node) !void {
        const info = node.blk().code_info orelse "";
        // The lines joined with newlines, or null if there are none
        const code = node.literal orelse "";

        // Backticks can't appear in the info string of a backtick fence.
        // The fence is longer than any run of its character in the code.
        const fence_char: u8 = if (std.mem.indexOfScalar(u8, info, '`') == null) '`' else '~';
        const fence_len = @max(3, longestRun(code, fence_char) + 1);

        try self.openLine();
        try self.out.appendNTimes(self.allocator, fence_char, fence_len);
        self.at_content_start = false;
        self.leading_digits = null;
        // Info strings are unescaped when parsed, so escape them again
        for (info, 0..) |c, i| {
            const next: u8 = if (i + 1 < info.len) info[i + 1] else 0;
            if (c == '\\' or (c == '&' and startsReference(next))) {
                try self.out.append(self.allocator, '\\');
            }
            try self.out.append(self.allocator, c);
        }
        if (node.literal != null) {
            var lines = std.mem.splitScalar(u8, code, '\n');
            while (lines.next()) |line| {
                try self.newline();
                if (line.len > 0) {
                    try self.markup(line);
                } else {
                    try self.out.appendSlice(self.allocator, std.mem.trimEnd(u8, self.prefix.items, " "));
                }
            }
        }
        try self.newline();
        try self.openLine();
        try self.out.appendNTimes(self.allocator, fence_char, fence_len);
        self.at_content_start = false;
    }

    // Returns whether to visit the node's children
    fn enter(self: *CommonMarkRenderer, node: *Node) !bool {
        switch (node.type) {
            .document => {},
            .block_quote => {
                try self.separate(node);
                try self.markup(">");
                if (node.first_child != null) {
                    try self.out.append(self.allocator, ' ');
                    self.at_content_start = true;
                    self.leading_digits = 0;
                }
                try self.prefix.appendSlice(self.allocator, "> ");
            },
            .list => try self.separate(node),
            .list_item => {
                try self.separate(node);
                var buf: [24]u8 = undefined;
                const marker = try listMarker(node, &buf);
                try self.markup(marker);
                if (node.first_child != null) {
                    try self.out.append(self.allocator, ' ');
                    self.at_content_start = true;
                    self.leading_digits = 0;
                }
                try self.prefix.appendNTimes(self.allocator, ' ', marker.len + 1);
            },
            .paragraph => try self.separate(node),
            .heading => {
                try self.separate(node);
                if (!spansLines(node)) {
                    var hashes: [6]u8 = @splat('#');
                    try self.markup(hashes[0..node.blk().heading_level]);
                    if (node.first_child != null) {
                        try self.out.append(self.allocator, ' ');
                        self.at_content_start = true;
                        self.leading_digits = 0;
                    }
                }
            },
            .thematic_break => {
                try self.separate(node);
                try self.markup(if (self.afterStarMarker()) "---" else "***");
            },
            .code_block => {
                try self.separate(node);
                try self.codeBlock(node);
            },
            .html_block => {
                try self.separate(node);
                try self.verbatim(node.literal orelse "");
            },

            .text => unreachable, // handled by textRun
            .softbreak => try self.newline(),
            .linebreak => {
                try self.markup("\\");
                try self.newline();
            },
            .code => try self.codeSpan(node.literal orelse ""),
            .html_inline => try self.verbatim(node.literal orelse ""),
            .emph => {
                try self.isolateOpener(node);
                try self.markup(emphDelimiter(node));
            },
            .strong => {
                try self.isolateOpener(node);
                try self.markup("**");
            },
            .link => {
                if (autolinkText(node)) |text| {
                    try self.markup("<");
                    try self.markup(text);
                    try self.markup(">");
                    return false;
                }
                try self.markup("[");
            },
            .image => try self.markup("!["),
        }
        return true;
    }

    fn exit(self: *CommonMarkRenderer, node: *Node) !void {
        switch (node.type) {
            .block_quote => self.prefix.shrinkRetainingCapacity(self.prefix.items.len - 2),
            .list_item => {
                var buf: [24]u8 = undefined;
                const marker = try listMarker(node, &buf);
                self.prefix.shrinkRetainingCapacity(self.prefix.items.len - marker.len - 1);
            },
            .heading => {
                if (spansLines(node)) {
                    // Setext underline
                    try self.newline();
                    try self.markup(if (node.blk().heading_level == 1) "===" else "---");
                }
            },
            .emph => {
                try self.markup(emphDelimiter(node));
                self.isolateCloser(node);
            },
            .strong => {
                try self.markup("**");
                self.isolateCloser(node);
            },
            .link, .image => try self.linkDestination(node),
            else => {},
        }
    }

    // ---- Inlines ----

    fn inEmphasis(node: *Node) bool {
        var p = node.parent;
        while (p) |pp| : (p = pp.parent) {
            switch (pp.type) {
                .emph, .strong => return true,
                .paragraph, .heading, .document => return false,
                else => {},
            }
        }
        return false;
    }

    // Whether a delimiter next to this character would be both left- and
    // right-flanking, i.e. it isn't whitespace or ASCII punctuation
    fn isWordChar(s: []const u8) bool {
        if (s.len == 0) return false;
        if (s[0] < 0x80) return std.ascii.isAlphanumeric(s[0]);
        return whitespaceLen(s) == 0;
    }

    // An emphasis delimiter with word characters on both sides can both open
    // and close, so inside other emphasis it could close that early (the
    // input may have avoided this with delimiter run lengths that the
    // output doesn't keep). Writing the character before it as a reference
    // (ending in `;`) leaves it only able to open.
    fn isolateOpener(self: *CommonMarkRenderer, node: *Node) !void {
        const prev = node.prev orelse return;
        if (prev.type != .text or !inEmphasis(node)) return;
        const out = self.out.items;
        if (out.len == 0 or out[out.len - 1] == '\n') return;
        var start = out.len - 1;
        while (start > 0 and out[start] & 0xC0 == 0x80) start -= 1;
        if (!isWordChar(out[start..])) return;
        const cp = std.unicode.utf8Decode(out[start..]) catch return;
        self.out.shrinkRetainingCapacity(start);
        try self.out.print(self.allocator, "&#{d};", .{cp});
    }

    // Likewise for a closer followed by a word character: the next text
    // starts with a reference, leaving the closer only able to close
    fn isolateCloser(self: *CommonMarkRenderer, node: *Node) void {
        const next = node.next orelse return;
        if (next.type != .text or !inEmphasis(node)) return;
        if (isWordChar(next.literal orelse "")) self.encode_next_char = true;
    }

    // `*`, or `_` for an emphasis that is the only child of `*` emphasis or
    // strong emphasis: `**x**` would be strong and `***x***` emphasis
    // around strong
    fn emphDelimiter(node: *Node) []const u8 {
        const parent = node.parent orelse return "*";
        if (node.prev != null or node.next != null) return "*";
        return switch (parent.type) {
            .strong => "_",
            .emph => if (std.mem.eql(u8, emphDelimiter(parent), "*")) "_" else "*",
            else => "*",
        };
    }

    fn codeSpan(self: *CommonMarkRenderer, code: []const u8) !void {
        // Delimit with the shortest backtick run that isn't in the code
        // Bit n set: a run of n backticks occurs (longer runs are rare
        // enough to count as one length)
        var used: u64 = 0;
        var current: usize = 0;
        for (code) |c| {
            if (c == '`') {
                current += 1;
            } else {
                used |= @as(u64, 1) << @intCast(@min(current, 63));
                current = 0;
            }
        }
        used |= @as(u64, 1) << @intCast(@min(current, 63));
        var ticks: usize = 1;
        while (ticks < 63 and used & (@as(u64, 1) << @intCast(ticks)) != 0) ticks += 1;

        // One space is stripped from each end when both ends have one (and
        // the code isn't all spaces), and a backtick at either end would
        // join the delimiters, so pad with a space in those cases
        const all_spaces = std.mem.indexOfNone(u8, code, " ") == null;
        const pad = code.len == 0 or code[0] == '`' or code[code.len - 1] == '`' or
            (!all_spaces and code[0] == ' ' and code[code.len - 1] == ' ');

        try self.openLine();
        try self.out.appendNTimes(self.allocator, '`', ticks);
        if (pad) try self.out.append(self.allocator, ' ');
        try self.out.appendSlice(self.allocator, code);
        if (pad) try self.out.append(self.allocator, ' ');
        try self.out.appendNTimes(self.allocator, '`', ticks);
        self.at_content_start = false;
        self.leading_digits = null;
    }

    fn linkDestination(self: *CommonMarkRenderer, node: *Node) !void {
        const url = node.lnk().url orelse "";
        const title = node.lnk().title orelse "";
        try self.markup("](");

        var pointy = url.len == 0;
        for (url) |c| {
            if (c <= ' ') pointy = true;
        }
        if (pointy) try self.out.append(self.allocator, '<');
        for (url, 0..) |c, i| {
            const next: u8 = if (i + 1 < url.len) url[i + 1] else 0;
            const escape = switch (c) {
                '\\', '<', '>' => true,
                '(', ')' => !pointy,
                '&' => startsReference(next),
                else => false,
            };
            if (escape) try self.out.append(self.allocator, '\\');
            try self.out.append(self.allocator, c);
        }
        if (pointy) try self.out.append(self.allocator, '>');

        if (title.len > 0) {
            try self.out.appendSlice(self.allocator, " \"");
            // A title spanning lines is in the middle of a paragraph, so
            // escape all punctuation lest a line read as a block start
            const multiline = std.mem.indexOfScalar(u8, title, '\n') != null;
            for (title, 0..) |c, i| {
                const next: u8 = if (i + 1 < title.len) title[i + 1] else 0;
                if (c == '\n') {
                    try self.newline();
                    try self.openLine();
                    continue;
                }
                const escape = c == '"' or c == '\\' or (c == '&' and startsReference(next)) or
                    (multiline and std.ascii.isPunctuation(c));
                if (escape) try self.out.append(self.allocator, '\\');
                try self.out.append(self.allocator, c);
            }
            try self.out.append(self.allocator, '"');
        }
        try self.out.append(self.allocator, ')');
    }

    // The text to write as `<text>` if this link can be written as an
    // autolink: no title, and its only child is text equal to its URL
    // (or to an email address with `mailto:` in front)
    fn autolinkText(node: *Node) ?[]const u8 {
        if (node.lnk().title) |t| if (t.len > 0) return null;
        const url = node.lnk().url orelse return null;
        const child = node.first_child orelse return null;
        if (child.type != .text or child.next != null) return null;
        const text = child.literal orelse return null;
        if (std.mem.eql(u8, url, text) and isUriAutolink(text)) return text;
        if (std.mem.startsWith(u8, url, "mailto:") and std.mem.eql(u8, url[7..], text) and isEmail(text)) return text;
        return null;
    }

    // scheme ":" followed by anything but whitespace, `<`, `>` and controls
    fn isUriAutolink(s: []const u8) bool {
        const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
        if (colon < 2 or colon > 32 or !std.ascii.isAlphabetic(s[0])) return false;
        for (s[1..colon]) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '.' or c == '-')) return false;
        }
        for (s[colon + 1 ..]) |c| {
            if (c <= ' ' or c == '<' or c == '>' or c == 0x7F) return false;
        }
        return true;
    }

    fn isEmail(s: []const u8) bool {
        const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
        if (at == 0) return false;
        for (s[0..at]) |c| {
            if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) != null)) return false;
        }
        var labels = std.mem.splitScalar(u8, s[at + 1 ..], '.');
        while (labels.next()) |label| {
            if (label.len == 0 or label.len > 63) return false;
            if (label[0] == '-' or label[label.len - 1] == '-') return false;
            for (label) |c| {
                if (!(std.ascii.isAlphanumeric(c) or c == '-')) return false;
            }
        }
        return true;
    }

    // `&` followed by this could start an entity or numeric reference
    fn startsReference(next: u8) bool {
        return std.ascii.isAlphanumeric(next) or next == '#';
    }

    // Unicode whitespace at the start of `s` (as for emphasis flanking), or 0
    fn whitespaceLen(s: []const u8) usize {
        if (s.len == 0) return 0;
        switch (s[0]) {
            ' ', '\t', '\n', '\r', 0x0C => return 1,
            else => {},
        }
        const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return 0;
        if (len < 2 or len > s.len) return 0;
        const cp = std.unicode.utf8Decode(s[0..len]) catch return 0;
        return switch (cp) {
            0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => len,
            else => 0,
        };
    }

    // Length of the whitespace at the end of `s`
    fn trailingWhitespaceStart(s: []const u8) usize {
        var end = s.len;
        while (end > 0) {
            // Step back one code point
            var start = end - 1;
            while (start > 0 and s[start] & 0xC0 == 0x80) start -= 1;
            if (whitespaceLen(s[start..end]) != end - start) break;
            end = start;
        }
        return end;
    }

    // Renders `first` and the text nodes right after it as one string;
    // returns the last of them
    fn textRun(self: *CommonMarkRenderer, first: *Node) !*Node {
        self.run.clearRetainingCapacity();
        var last = first;
        while (true) {
            try self.run.appendSlice(self.allocator, last.literal orelse "");
            const next = last.next orelse break;
            if (next.type != .text) break;
            last = next;
        }
        const s = self.run.items;

        // Whitespace that would be stripped or change the parse is written
        // as character references: at the start of a line, at the end of a
        // line or block, and just inside emphasis delimiters
        const in_emph = first.parent != null and (first.parent.?.type == .emph or first.parent.?.type == .strong);
        const protect_start = in_emph and first.prev == null;
        const next_type: ?NodeType = if (last.next) |n| n.type else null;
        const protect_end = next_type == null or next_type == .softbreak or next_type == .linebreak;
        const tail = if (protect_end) trailingWhitespaceStart(s) else s.len;

        try self.openLine();
        var i: usize = 0;
        var leading = protect_start;
        if (self.encode_next_char) {
            self.encode_next_char = false;
            if (s.len > 0) {
                const len = std.unicode.utf8ByteSequenceLength(s[0]) catch 1;
                const cp = std.unicode.utf8Decode(s[0..@min(len, s.len)]) catch s[0];
                try self.out.print(self.allocator, "&#{d};", .{cp});
                i = @min(len, s.len);
                self.at_content_start = false;
                self.leading_digits = null;
            }
        }
        while (i < s.len) {
            const c = s[i];
            const ws = whitespaceLen(s[i..]);
            // Line endings in text (from character references) would
            // otherwise end the line
            const line_ending = c == '\n' or c == '\r';
            if (line_ending or (ws > 0 and (self.at_content_start or leading or i >= tail))) {
                const cp: u21 = if (ws == 1) c else try std.unicode.utf8Decode(s[i .. i + ws]);
                try self.out.print(self.allocator, "&#{d};", .{cp});
                i += ws;
                self.at_content_start = false;
                self.leading_digits = null;
                continue;
            }
            leading = false;

            const next: u8 = if (i + 1 < s.len) s[i + 1] else 0;
            if (self.needsEscape(c, next, i + 1 == s.len)) {
                try self.out.append(self.allocator, '\\');
            }
            try self.out.append(self.allocator, c);

            if (self.leading_digits) |n| {
                self.leading_digits = if (std.ascii.isDigit(c)) n + 1 else null;
            }
            self.at_content_start = false;
            i += 1;
        }
        return last;
    }

    fn needsEscape(self: *CommonMarkRenderer, c: u8, next: u8, last_in_run: bool) bool {
        return switch (c) {
            // Inline markup anywhere; `#` could also close an ATX heading
            '\\', '`', '*', '_', '[', ']', '<', '>', '#' => true,
            // `!` right before a link would make it an image
            '!' => last_in_run,
            '&' => startsReference(next),
            // Block markers at the start of a line
            '-', '+', '=', '~' => self.at_content_start or
                (self.options.smart and c == '-' and next == '-'),
            // An ordered list marker after leading digits
            '.', ')' => (self.leading_digits != null and self.leading_digits.? > 0) or
                (self.options.smart and c == '.' and next == '.'),
            '\'', '"' => self.options.smart,
            else => false,
        };
    }
};

fn toCommonMark(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const Parser = @import("parser.zig").Parser;
    var parser = try Parser.init(allocator);
    defer parser.deinit();
    var renderer = CommonMarkRenderer.init(allocator, .{});
    defer renderer.deinit();
    return renderer.render(try parser.parse(input));
}

test "commonmark output" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "Title\n=====\n\ntext *em* __strong__\nmore", "# Title\n\ntext *em* **strong**\nmore\n" },
        .{ "Two\nlines\n---", "Two\nlines\n---\n" },
        .{ "* a\n* b\n\n  c\n", "* a\n\n* b\n\n  c\n" },
        .{ "1) x\n2) y\n", "1) x\n2) y\n" },
        .{ "> quote\n>\n>     code\n", "> quote\n>\n> ```\n> code\n> ```\n" },
        .{ "<http://a.b> [l](/u \"t\") ![i](</a b>)", "<http://a.b> [l](/u \"t\") ![i](</a b>)\n" },
        .{ "\\*not em\\* `` a`b ``\n\n1\\. x\n\n\\- y", "\\*not em\\* ``a`b``\n\n1\\. x\n\n\\- y\n" },
        .{ "***\n- ***\n* ---", "***\n\n- ***\n\n* ---\n" },
        .{ "```\n\n```\n\n```\n```", "```\n\n```\n\n```\n```\n" },
        .{ "**_a_** *_b_*", "**_a_** *_b_*\n" },
        .{ "*****Hello*world****", "\\*\\****Hell&#111;*world****\n" },
        .{ "foo*bar*baz", "foo*bar*baz\n" },
        .{ "&#32;&#32;&#32;&#32;x *&#32;y&#32;*", "&#32;   x *&#32;y&#32;*\n" },
    };
    for (cases) |c| {
        const out = try toCommonMark(allocator, c[0]);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(c[1], out);
    }
}

test "commonmark output of deeply nested emphasis" {
    // Must not recurse: this nests 10000 strong nodes
    const allocator = std.testing.allocator;
    const n = 20000;
    const input = try allocator.alloc(u8, 2 * n + 2);
    defer allocator.free(input);
    @memset(input, '*');
    input[n] = 'a';
    input[2 * n + 1] = '\n';
    const out = try toCommonMark(allocator, input[0 .. 2 * n + 1]);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(input, out);
}
