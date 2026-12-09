const std = @import("std");
const Node = @import("node.zig").Node;
const NodeType = @import("node.zig").NodeType;
const RefDef = @import("node.zig").RefDef;
const entities = @import("entities.zig");
const scanner = @import("scanner.zig");

pub const InlineParser = struct {
    allocator: std.mem.Allocator,
    arena_allocator: std.mem.Allocator,
    refmap: *const std.StringHashMap(RefDef),

    pub fn init(allocator: std.mem.Allocator, arena_allocator: std.mem.Allocator, refmap: *const std.StringHashMap(RefDef)) InlineParser {
        return InlineParser{
            .allocator = allocator,
            .arena_allocator = arena_allocator,
            .refmap = refmap,
        };
    }

    pub fn processInlines(self: *InlineParser, root: *Node) !void {
        // Collect the text-containing blocks first (iteratively, so deep
        // nesting can't overflow the stack), then parse their inlines.
        // Parsing replaces their children, so it can't be done mid-walk.
        var blocks: std.ArrayList(*Node) = .{};
        defer blocks.deinit(self.allocator);

        var it = root.descendants();
        while (it.next()) |node| {
            switch (node.type) {
                .paragraph, .heading => try blocks.append(self.allocator, node),
                else => {},
            }
        }

        for (blocks.items) |node| {
            try self.parseInlineContent(node);
        }
    }

    fn parseInlineContent(self: *InlineParser, block_node: *Node) !void {
        // Collect all text content from the block
        var text_buffer = try std.ArrayList(u8).initCapacity(self.allocator, 256);
        defer text_buffer.deinit(self.allocator);

        var child = block_node.first_child;
        while (child) |c| {
            if (c.type == .text) {
                if (c.literal) |lit| {
                    try text_buffer.appendSlice(self.allocator, lit);
                }
            } else if (c.type == .softbreak) {
                try text_buffer.append(self.allocator, '\n');
            }
            child = c.next;
        }

        if (text_buffer.items.len == 0) return;

        // Remove all existing children
        while (block_node.first_child) |c| {
            c.unlink();
        }

        // Parse the text content as inlines. Nodes keep slices of the text,
        // so it needs to live as long as the tree.
        const text = try self.arena_allocator.dupe(u8, text_buffer.items);
        try self.parseInlines(block_node, text);
    }

    // A run of `*` or `_` on the emphasis delimiter stack
    const Delimiter = struct {
        char: u8, // '*' or '_'
        num: usize, // number of delimiters remaining (== node.literal.len)
        orig_num: usize, // original length of the run
        node: *Node, // text node holding the run
        pos: usize, // position of the run in the text
        can_open: bool,
        can_close: bool,
        prev: ?*Delimiter,
        next: ?*Delimiter,
    };

    // A `[` or `![` waiting for its `]`
    const Bracket = struct {
        node: *Node, // text node holding "[" or "!["
        text_pos: usize, // index just past the '['
        image: bool,
        seq: usize, // push order; links formed later deactivate it
        bracket_after: bool, // another bracket was opened after this one
        prev_delim: ?*Delimiter, // top of the delimiter stack when pushed
    };

    // Remembers failed forward scans so they aren't repeated from every
    // later start position, which would be quadratic on adversarial input.
    // Valid because the parser only moves forward through the text.
    const ScanMemo = struct {
        // Some scan for closing backticks reached the end of the text
        backticks_scanned: bool = false,
        // Run length n -> start of the last run of n backticks seen by any scan
        backtick_last: std.AutoHashMapUnmanaged(usize, usize) = .{},
        // A scan for the end of a link title closed by `"`, `'` or `)` found none
        no_title_end: [3]bool = .{ false, false, false },
        // A scan for these raw HTML terminators found none
        no_comment_end: bool = false, // -->
        no_pi_end: bool = false, // ?>
        no_decl_end: bool = false, // >
        no_cdata_end: bool = false, // ]]>
    };

    // State of the inline parse of one paragraph or heading
    const Subject = struct {
        text: []const u8,
        parent: *Node,
        pos: usize = 0,
        // Start of literal text not yet emitted as a text node
        text_start: usize = 0,
        delim_top: ?*Delimiter = null,
        brackets: std.ArrayList(Bracket) = .{},
        bracket_seq: usize = 0,
        // Brackets with seq <= this are inactive (a link formed after them)
        last_link_seq: usize = 0,
        memo: ScanMemo = .{},
    };

    // Per spec, link labels are at most 999 characters
    const max_link_label_len = 999;
    // Limit on nested parentheses in a link destination (as cmark does)
    const max_link_paren_depth = 32;


    // Check if a character is Unicode whitespace
    // Unicode whitespace: Zs category, tab, line feed, form feed, carriage return
    fn isUnicodeWhitespace(ch: u8) bool {
        return switch (ch) {
            ' ', '\t', '\n', '\r', 0x0C => true, // space, tab, LF, CR, FF
            0xA0 => true, // non-breaking space (U+00A0)
            else => false,
        };
    }

    // Check if a Unicode codepoint is punctuation
    // Unicode punctuation: P or S general categories
    // This includes ASCII punctuation, plus Unicode punctuation and symbols (including currency symbols)
    fn isUnicodePunctuationCodepoint(codepoint: u21) bool {
        // ASCII punctuation characters
        if ((codepoint >= 0x21 and codepoint <= 0x2F) or
            (codepoint >= 0x3A and codepoint <= 0x40) or
            (codepoint >= 0x5B and codepoint <= 0x60) or
            (codepoint >= 0x7B and codepoint <= 0x7E))
        {
            return true;
        }

        // Latin-1 punctuation and symbols (includes currency symbols £, ¤, ¥, etc.)
        if (codepoint >= 0xA0 and codepoint <= 0xBF) {
            return true;
        }

        // General punctuation block
        if (codepoint >= 0x2000 and codepoint <= 0x206F) {
            return true;
        }

        // Currency symbols (includes €)
        if (codepoint >= 0x20A0 and codepoint <= 0x20CF) {
            return true;
        }

        // Additional common punctuation ranges
        if (codepoint >= 0x2E00 and codepoint <= 0x2E7F) { // Supplemental punctuation
            return true;
        }

        // Other common symbols
        if ((codepoint >= 0x2190 and codepoint <= 0x21FF) or // Arrows
            (codepoint >= 0x2200 and codepoint <= 0x22FF) or // Mathematical operators
            (codepoint >= 0x2300 and codepoint <= 0x23FF) or // Miscellaneous technical
            (codepoint >= 0x2400 and codepoint <= 0x243F) or // Control pictures
            (codepoint >= 0x2440 and codepoint <= 0x245F) or // OCR
            (codepoint >= 0x2460 and codepoint <= 0x24FF) or // Enclosed alphanumerics
            (codepoint >= 0x2500 and codepoint <= 0x257F) or // Box drawing
            (codepoint >= 0x2580 and codepoint <= 0x259F) or // Block elements
            (codepoint >= 0x25A0 and codepoint <= 0x25FF) or // Geometric shapes
            (codepoint >= 0x2600 and codepoint <= 0x26FF) or // Miscellaneous symbols
            (codepoint >= 0x2700 and codepoint <= 0x27BF))   // Dingbats
        {
            return true;
        }

        return false;
    }

    // Check if a character (byte sequence) at position is Unicode punctuation
    fn isUnicodePunctuation(ch: u8) bool {
        // For ASCII, check directly
        return isUnicodePunctuationCodepoint(ch);
    }

    // Get the Unicode codepoint after a position (returns null if at end or on error)
    fn getCodepointAfter(text: []const u8, pos: usize) ?u21 {
        if (pos >= text.len) return null;

        const byte_len = std.unicode.utf8ByteSequenceLength(text[pos]) catch return null;
        if (pos + byte_len > text.len) return null;

        return std.unicode.utf8Decode(text[pos..pos+byte_len]) catch null;
    }

    // Get the Unicode codepoint before a position (returns null if at start or on error)
    fn getCodepointBefore(text: []const u8, pos: usize) ?u21 {
        if (pos == 0) return null;

        // Scan backwards to find the start of the UTF-8 sequence
        var i: usize = pos;
        while (i > 0) : (i -= 1) {
            const byte = text[i - 1];
            // Check if this is the start of a UTF-8 sequence (not a continuation byte)
            if ((byte & 0x80) == 0 or (byte & 0xC0) == 0xC0) {
                const start = i - 1;
                const byte_len = std.unicode.utf8ByteSequenceLength(text[start]) catch return null;
                if (start + byte_len != pos) return null; // Not immediately before pos
                return std.unicode.utf8Decode(text[start..pos]) catch null;
            }
            // Don't scan back more than 4 bytes (max UTF-8 sequence length)
            if (pos - i >= 4) return null;
        }
        return null;
    }

    // Check if a delimiter run is left-flanking
    // A left-flanking delimiter run is:
    // (1) not followed by Unicode whitespace, AND
    // (2a) not followed by Unicode punctuation, OR
    // (2b) followed by Unicode punctuation AND preceded by whitespace or punctuation
    fn isLeftFlanking(text: []const u8, pos: usize, length: usize) bool {
        const after_pos = pos + length;

        // Get the codepoint after the delimiter run
        const after_cp = getCodepointAfter(text, after_pos);

        // Get the codepoint before the delimiter run
        const before_cp = getCodepointBefore(text, pos);

        // (1) not followed by Unicode whitespace
        // Beginning and end of line count as whitespace
        if (after_cp == null) {
            return false;
        }

        // Check if it's ASCII whitespace or non-breaking space
        if (after_cp.? <= 0xFF and isUnicodeWhitespace(@intCast(after_cp.?))) {
            return false;
        }

        // (2a) not followed by Unicode punctuation
        if (!isUnicodePunctuationCodepoint(after_cp.?)) {
            return true;
        }

        // (2b) followed by Unicode punctuation AND preceded by whitespace or punctuation
        // Note: null (beginning of line) counts as whitespace
        if (before_cp == null) {
            return true;
        }

        if (before_cp.? <= 0xFF and isUnicodeWhitespace(@intCast(before_cp.?))) {
            return true;
        }

        if (isUnicodePunctuationCodepoint(before_cp.?)) {
            return true;
        }

        return false;
    }

    // Check if a delimiter run is right-flanking
    // A right-flanking delimiter run is:
    // (1) not preceded by Unicode whitespace, AND
    // (2a) not preceded by Unicode punctuation, OR
    // (2b) preceded by Unicode punctuation AND followed by whitespace or punctuation
    fn isRightFlanking(text: []const u8, pos: usize, length: usize) bool {
        const after_pos = pos + length;

        // Get the codepoint after the delimiter run
        const after_cp = getCodepointAfter(text, after_pos);

        // Get the codepoint before the delimiter run
        const before_cp = getCodepointBefore(text, pos);

        // (1) not preceded by Unicode whitespace
        // Beginning and end of line count as whitespace
        if (before_cp == null) {
            return false;
        }

        // Check if it's ASCII whitespace or non-breaking space
        if (before_cp.? <= 0xFF and isUnicodeWhitespace(@intCast(before_cp.?))) {
            return false;
        }

        // (2a) not preceded by Unicode punctuation
        if (!isUnicodePunctuationCodepoint(before_cp.?)) {
            return true;
        }

        // (2b) preceded by Unicode punctuation AND followed by whitespace or punctuation
        // Note: null (end of line) counts as whitespace
        if (after_cp == null) {
            return true;
        }

        if (after_cp.? <= 0xFF and isUnicodeWhitespace(@intCast(after_cp.?))) {
            return true;
        }

        if (isUnicodePunctuationCodepoint(after_cp.?)) {
            return true;
        }

        return false;
    }

    // Check if a delimiter run can open emphasis (rules 1-2, 5-6)
    fn canOpenEmphasis(self: *InlineParser, text: []const u8, pos: usize, length: usize, char: u8) bool {
        _ = self;
        const left_flanking = isLeftFlanking(text, pos, length);
        if (!left_flanking) return false;

        // For '*', can open if left-flanking
        if (char == '*') {
            return true;
        }

        // For '_', can open if left-flanking AND
        // (not right-flanking OR preceded by punctuation)
        if (char == '_') {
            const right_flanking = isRightFlanking(text, pos, length);
            if (!right_flanking) {
                return true;
            }
            // Check if preceded by punctuation (using full Unicode codepoint)
            const before_cp = getCodepointBefore(text, pos);
            if (before_cp != null and isUnicodePunctuationCodepoint(before_cp.?)) {
                return true;
            }
            return false;
        }

        return false;
    }

    // Check if a delimiter run can close emphasis (rules 3-4, 7-8)
    fn canCloseEmphasis(self: *InlineParser, text: []const u8, pos: usize, length: usize, char: u8) bool {
        _ = self;
        const right_flanking = isRightFlanking(text, pos, length);
        if (!right_flanking) return false;

        // For '*', can close if right-flanking
        if (char == '*') {
            return true;
        }

        // For '_', can close if right-flanking AND
        // (not left-flanking OR followed by punctuation)
        if (char == '_') {
            const left_flanking = isLeftFlanking(text, pos, length);
            if (!left_flanking) {
                return true;
            }
            // Check if followed by punctuation (using full Unicode codepoint)
            const after_pos = pos + length;
            const after_cp = getCodepointAfter(text, after_pos);
            if (after_cp != null and isUnicodePunctuationCodepoint(after_cp.?)) {
                return true;
            }
            return false;
        }

        return false;
    }

    // Parses `text` as inline content and appends the result to `parent`.
    // Follows the reference algorithm from the CommonMark spec appendix: a
    // single forward pass with a delimiter stack for emphasis and a bracket
    // stack for links, so no part of the text is parsed more than once.
    // `text` must outlive the resulting nodes (it should be arena-owned).
    fn parseInlines(self: *InlineParser, parent: *Node, text: []const u8) anyerror!void {
        if (text.len == 0) return;

        var s = Subject{ .text = text, .parent = parent };
        defer s.brackets.deinit(self.allocator);
        defer s.memo.backtick_last.deinit(self.allocator);

        while (s.pos < text.len) {
            switch (text[s.pos]) {
                '`' => try self.handleBackticks(&s),
                '\\' => try self.handleBackslash(&s),
                '&' => try self.handleEntity(&s),
                '<' => try self.handleAngle(&s),
                '*', '_' => try self.handleDelimiters(&s),
                '[' => try self.pushBracket(&s, false),
                '!' => {
                    if (s.pos + 1 < text.len and text[s.pos + 1] == '[') {
                        try self.pushBracket(&s, true);
                    } else {
                        s.pos += 1;
                    }
                },
                ']' => try self.handleCloseBracket(&s),
                '\n' => try self.handleNewline(&s),
                else => s.pos += 1,
            }
        }

        try self.flushText(&s, s.pos);
        try self.processEmphasis(&s, null);
    }

    // Emits pending literal text up to `end` as a text node
    fn flushText(self: *InlineParser, s: *Subject, end: usize) !void {
        if (end > s.text_start) {
            try self.addTextNode(s.parent, s.text[s.text_start..end]);
        }
        s.text_start = end;
    }

    // Emits pending text, then `node`, and resumes literal text at `resume_pos`
    fn emitNode(self: *InlineParser, s: *Subject, node: *Node, start: usize, resume_pos: usize) !void {
        try self.flushText(s, start);
        s.parent.appendChild(node);
        s.pos = resume_pos;
        s.text_start = resume_pos;
    }

    fn handleBackticks(self: *InlineParser, s: *Subject) !void {
        const text = s.text;
        const start = s.pos;
        var after_open = start;
        while (after_open < text.len and text[after_open] == '`') after_open += 1;
        const open_len = after_open - start;

        const close_start = try self.scanClosingBackticks(s, after_open, open_len) orelse {
            // No closer: the backticks are literal text
            s.pos = after_open;
            return;
        };

        // Convert line endings to spaces (but don't collapse multiple spaces)
        const processed = try self.convertLineEndingsToSpaces(text[after_open..close_start]);
        defer self.allocator.free(processed);

        // Strip one space from each end if both are present, unless the
        // content consists entirely of spaces
        var content: []const u8 = processed;
        if (content.len >= 2 and content[0] == ' ' and content[content.len - 1] == ' ' and
            std.mem.indexOfNone(u8, content, " ") != null)
        {
            content = content[1 .. content.len - 1];
        }

        const code_node = try Node.create(self.arena_allocator, .code);
        code_node.literal = try self.arena_allocator.dupe(u8, content);
        try self.emitNode(s, code_node, start, close_start + open_len);
    }

    // Finds the start of the next run of exactly `open_len` backticks at or
    // after `from`, or null.
    fn scanClosingBackticks(self: *InlineParser, s: *Subject, from: usize, open_len: usize) !?usize {
        const memo = &s.memo;
        if (memo.backticks_scanned) {
            const last = memo.backtick_last.get(open_len) orelse return null;
            if (last < from) return null;
        }

        const text = s.text;
        var j = from;
        while (std.mem.indexOfScalarPos(u8, text, j, '`')) |run_start| {
            var run_end = run_start;
            while (run_end < text.len and text[run_end] == '`') run_end += 1;
            const run_len = run_end - run_start;
            const entry = try memo.backtick_last.getOrPut(self.allocator, run_len);
            if (!entry.found_existing or entry.value_ptr.* < run_start) entry.value_ptr.* = run_start;
            if (run_len == open_len) return run_start;
            j = run_end;
        }
        memo.backticks_scanned = true;
        return null;
    }

    fn handleBackslash(self: *InlineParser, s: *Subject) !void {
        const text = s.text;
        const start = s.pos;
        if (start + 1 < text.len) {
            const next_ch = text[start + 1];
            if (next_ch == '\n') {
                // Backslash at end of line: hard line break
                const br = try Node.create(self.arena_allocator, .linebreak);
                try self.emitNode(s, br, start, skipLeadingSpaces(text, start + 2));
                return;
            }
            if (isAsciiPunctuation(next_ch)) {
                // Escaped character becomes literal text
                try self.flushText(s, start);
                try self.addTextNode(s.parent, text[start + 1 .. start + 2]);
                s.pos = start + 2;
                s.text_start = s.pos;
                return;
            }
        }
        s.pos += 1;
    }

    fn handleEntity(self: *InlineParser, s: *Subject) !void {
        if (entities.decodeEntity(s.text, s.pos)) |result| {
            const start = s.pos;
            try self.flushText(s, start);
            // result.str may point at a shared static buffer, so copy it
            try self.addTextNode(s.parent, try self.arena_allocator.dupe(u8, result.str));
            s.pos = start + result.len;
            s.text_start = s.pos;
        } else {
            s.pos += 1;
        }
    }

    fn handleAngle(self: *InlineParser, s: *Subject) !void {
        const start = s.pos;
        if (try self.parseAutolink(s.text, start)) |result| {
            const link_node = try Node.create(self.arena_allocator, .link);
            link_node.link_url = result.url;
            link_node.link_title = null;

            // For email autolinks, display just the email (without "mailto:")
            const text_node = try Node.create(self.arena_allocator, .text);
            text_node.literal = if (std.mem.startsWith(u8, result.url, "mailto:")) result.url[7..] else result.url;
            link_node.appendChild(text_node);

            try self.emitNode(s, link_node, start, start + result.len);
            return;
        }

        if (self.parseRawHtml(s.text, start, &s.memo)) |html_len| {
            const html_node = try Node.create(self.arena_allocator, .html_inline);
            html_node.literal = s.text[start .. start + html_len];
            try self.emitNode(s, html_node, start, start + html_len);
            return;
        }

        s.pos += 1;
    }

    fn handleDelimiters(self: *InlineParser, s: *Subject) !void {
        const text = s.text;
        const start = s.pos;
        const ch = text[start];
        var end = start;
        while (end < text.len and text[end] == ch) end += 1;
        const run_len = end - start;

        const delim_node = try Node.create(self.arena_allocator, .text);
        delim_node.literal = text[start..end];
        try self.emitNode(s, delim_node, start, end);

        const can_open = self.canOpenEmphasis(text, start, run_len, ch);
        const can_close = self.canCloseEmphasis(text, start, run_len, ch);
        if (can_open or can_close) {
            const delim = try self.arena_allocator.create(Delimiter);
            delim.* = .{
                .char = ch,
                .num = run_len,
                .orig_num = run_len,
                .node = delim_node,
                .pos = start,
                .can_open = can_open,
                .can_close = can_close,
                .prev = s.delim_top,
                .next = null,
            };
            if (s.delim_top) |top| top.next = delim;
            s.delim_top = delim;
        }
    }

    fn pushBracket(self: *InlineParser, s: *Subject, image: bool) !void {
        const start = s.pos;
        const end = start + @as(usize, if (image) 2 else 1);
        const node = try Node.create(self.arena_allocator, .text);
        node.literal = s.text[start..end];
        try self.emitNode(s, node, start, end);

        if (s.brackets.items.len > 0) {
            s.brackets.items[s.brackets.items.len - 1].bracket_after = true;
        }
        s.bracket_seq += 1;
        try s.brackets.append(self.allocator, .{
            .node = node,
            .text_pos = end,
            .image = image,
            .seq = s.bracket_seq,
            .bracket_after = false,
            .prev_delim = s.delim_top,
        });
    }

    fn handleCloseBracket(self: *InlineParser, s: *Subject) !void {
        const text = s.text;
        const close_pos = s.pos;
        const after = close_pos + 1;

        // Without a usable opener, `]` is literal text
        if (s.brackets.items.len == 0) {
            s.pos = after;
            return;
        }
        const opener = s.brackets.items[s.brackets.items.len - 1];
        if (!opener.image and opener.seq <= s.last_link_seq) {
            // Links may not contain other links: an opener that precedes a
            // completed link can no longer start one
            _ = s.brackets.pop();
            s.pos = after;
            return;
        }

        var url: []const u8 = undefined;
        var title: ?[]const u8 = null;
        var end: usize = undefined;
        var found = false;

        if (parseLinkTail(text, after, &s.memo)) |tail| {
            // Inline link: [text](destination "title")
            const processed_url = try self.processEscapesAndEntities(tail.url);
            defer self.allocator.free(processed_url);
            url = try self.arena_allocator.dupe(u8, processed_url);
            if (tail.title) |t| {
                const processed_title = try self.processEscapesAndEntities(t);
                defer self.allocator.free(processed_title);
                title = try self.arena_allocator.dupe(u8, processed_title);
            }
            end = tail.end;
            found = true;
        } else {
            // Reference link: [text][label], [text][] or [text]
            var label: ?[]const u8 = null;
            end = after;
            if (scanLinkLabel(text, after)) |l| {
                label = l.label;
                end = l.end;
            }
            if ((label == null or label.?.len == 0) and !opener.bracket_after) {
                // Collapsed or shortcut reference: the link text is the label
                label = text[opener.text_pos..close_pos];
                if (label.?.len == 0) label = null;
            }
            if (label) |lbl| {
                if (lbl.len <= max_link_label_len) {
                    const normalized = try self.normalizeRefLabel(lbl);
                    defer self.allocator.free(normalized);
                    if (self.refmap.get(normalized)) |ref_def| {
                        url = ref_def.url;
                        title = ref_def.title;
                        found = true;
                    }
                }
            }
        }

        if (!found) {
            _ = s.brackets.pop();
            s.pos = after;
            return;
        }

        try self.flushText(s, close_pos);

        const link_node = try Node.create(self.arena_allocator, if (opener.image) .image else .link);
        link_node.link_url = url;
        link_node.link_title = title;

        // Everything after the opener becomes the link text
        var child = opener.node.next;
        while (child) |c| {
            const next = c.next;
            c.unlink();
            link_node.appendChild(c);
            child = next;
        }
        s.parent.appendChild(link_node);

        // Resolve emphasis inside the link text, then drop the opener
        try self.processEmphasis(s, opener.prev_delim);
        opener.node.unlink();
        _ = s.brackets.pop();
        if (!opener.image) {
            s.last_link_seq = s.bracket_seq;
        }

        s.pos = end;
        s.text_start = end;
    }

    fn handleNewline(self: *InlineParser, s: *Subject) !void {
        const text = s.text;
        const nl = s.pos;

        // Trailing spaces before the newline are dropped; two or more make
        // it a hard line break
        var text_end = nl;
        while (text_end > s.text_start and text[text_end - 1] == ' ') text_end -= 1;
        const hard = nl - text_end >= 2;

        try self.flushText(s, text_end);
        const br = try Node.create(self.arena_allocator, if (hard) .linebreak else .softbreak);
        try self.emitNode(s, br, text_end, skipLeadingSpaces(text, nl + 1));
    }

    fn skipLeadingSpaces(text: []const u8, from: usize) usize {
        var i = from;
        while (i < text.len and text[i] == ' ') i += 1;
        return i;
    }

    // Parses an inline link's `(destination "title")` starting at `pos`.
    fn parseLinkTail(text: []const u8, pos: usize, memo: *ScanMemo) ?struct { url: []const u8, title: ?[]const u8, end: usize } {
        if (pos >= text.len or text[pos] != '(') return null;
        var p = skipLinkWhitespace(text, pos + 1);

        var url_start = p;
        var url_end = p;
        if (p < text.len and text[p] == '<') {
            // <destination>: no line endings or unescaped `<`
            url_start = p + 1;
            p += 1;
            while (true) {
                if (p >= text.len or text[p] == '\n' or text[p] == '<') return null;
                if (text[p] == '\\' and p + 1 < text.len) {
                    p += 2;
                    continue;
                }
                if (text[p] == '>') break;
                p += 1;
            }
            url_end = p;
            p += 1;
        } else {
            // Bare destination: balanced parentheses, no spaces or controls
            var depth: usize = 0;
            while (p < text.len) {
                const c = text[p];
                if (c == '\\' and p + 1 < text.len and scanner.isAsciiPunctuation(text[p + 1])) {
                    p += 2;
                    continue;
                }
                if (c == '(') {
                    depth += 1;
                    if (depth > max_link_paren_depth) return null;
                } else if (c == ')') {
                    if (depth == 0) break;
                    depth -= 1;
                } else if (c == ' ' or c == '\t' or c == '\n' or scanner.isControl(c)) {
                    break;
                }
                p += 1;
            }
            if (depth != 0) return null;
            url_end = p;
        }

        const before_ws = p;
        p = skipLinkWhitespace(text, p);

        // Optional title, which must be separated from the destination by whitespace
        var title: ?[]const u8 = null;
        if (p > before_ws and p < text.len and (text[p] == '"' or text[p] == '\'' or text[p] == '(')) {
            const closing: u8 = if (text[p] == '(') ')' else text[p];
            // A failed scan for this closer means later ones fail too: a
            // title starts just after its opening delimiter, never inside a
            // run of backslashes, so escapes read the same from any start.
            const memo_slot = &memo.no_title_end[switch (closing) {
                '"' => 0,
                '\'' => 1,
                else => 2,
            }];
            if (memo_slot.*) return null;
            const title_start = p + 1;
            var q = title_start;
            while (q < text.len and text[q] != closing) {
                if (text[q] == '\\' and q + 1 < text.len) q += 1;
                q += 1;
            }
            if (q >= text.len) {
                memo_slot.* = true;
                return null;
            }
            title = text[title_start..q];
            p = skipLinkWhitespace(text, q + 1);
        }

        if (p >= text.len or text[p] != ')') return null;
        return .{ .url = text[url_start..url_end], .title = title, .end = p + 1 };
    }

    fn skipLinkWhitespace(text: []const u8, from: usize) usize {
        var i = from;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n')) i += 1;
        return i;
    }

    // Scans a link label `[...]` at `pos`. An empty label (`[]`) is returned
    // as an empty slice.
    fn scanLinkLabel(text: []const u8, pos: usize) ?struct { label: []const u8, end: usize } {
        if (pos >= text.len or text[pos] != '[') return null;
        var j = pos + 1;
        while (j < text.len and j - pos <= max_link_label_len + 1) {
            switch (text[j]) {
                '\\' => j += if (j + 1 < text.len) 2 else 1,
                '[' => return null,
                ']' => {
                    const label = text[pos + 1 .. j];
                    // A non-empty label needs a non-whitespace character
                    if (label.len > 0 and std.mem.indexOfNone(u8, label, " \t\n") == null) return null;
                    return .{ .label = label, .end = j + 1 };
                },
                else => j += 1,
            }
        }
        return null;
    }

    fn removeDelimiter(s: *Subject, d: *Delimiter) void {
        if (d.prev) |p| p.next = d.next;
        if (d.next) |n| n.prev = d.prev else s.delim_top = d.prev;
        d.prev = null;
        d.next = null;
    }

    // Resolves emphasis among the delimiters above `stack_bottom`, then
    // removes them from the stack ("process emphasis" in the spec).
    fn processEmphasis(self: *InlineParser, s: *Subject, stack_bottom: ?*Delimiter) !void {
        // Delimiters are compared by key = position + 1 (0 = below all).
        // openers_bottom[char][closer can open][closer length % 3]: openers
        // with keys at or below this are known not to match such a closer.
        // Positions rather than pointers, since delimiters get removed.
        const base: usize = if (stack_bottom) |sb| sb.pos + 1 else 0;
        var openers_bottom: [2][2][3]usize = undefined;
        for (&openers_bottom) |*a| for (a) |*b| for (b) |*c| {
            c.* = base;
        };

        // Start at the first delimiter above stack_bottom
        var closer_opt: ?*Delimiter = null;
        var d = s.delim_top;
        while (d) |dd| {
            if (dd == stack_bottom) break;
            closer_opt = dd;
            d = dd.prev;
        }

        while (closer_opt) |closer| {
            if (!closer.can_close) {
                closer_opt = closer.next;
                continue;
            }

            const ci: usize = if (closer.char == '*') 0 else 1;
            const oi: usize = if (closer.can_open) 1 else 0;
            const mi = closer.orig_num % 3;

            // Look back for a matching opener
            var opener_opt = closer.prev;
            while (opener_opt) |op| {
                if (op.pos + 1 <= openers_bottom[ci][oi][mi]) {
                    opener_opt = null;
                    break;
                }
                if (op.can_open and op.char == closer.char) {
                    // Rule of 3: if either can both open and close, the sum of
                    // lengths can't be a multiple of 3 unless both are
                    const odd_match = (closer.can_open or op.can_close) and
                        closer.orig_num % 3 != 0 and
                        (op.orig_num + closer.orig_num) % 3 == 0;
                    if (!odd_match) break;
                }
                opener_opt = op.prev;
            }

            if (opener_opt) |opener| {
                closer_opt = try self.insertEmphasis(s, opener, closer);
            } else {
                const next = closer.next;
                // Nothing at or below here can match closers like this one
                openers_bottom[ci][oi][mi] = if (closer.prev) |p| @max(base, p.pos + 1) else base;
                if (!closer.can_open) removeDelimiter(s, closer);
                closer_opt = next;
            }
        }

        // All delimiters above stack_bottom are done
        while (s.delim_top) |top| {
            if (top == stack_bottom) break;
            removeDelimiter(s, top);
        }
    }

    // Wraps the nodes between a matched opener and closer in an emphasis or
    // strong node. Returns the closer to continue with.
    fn insertEmphasis(self: *InlineParser, s: *Subject, opener: *Delimiter, closer: *Delimiter) !?*Delimiter {
        const use: usize = if (opener.num >= 2 and closer.num >= 2) 2 else 1;
        opener.num -= use;
        closer.num -= use;
        opener.node.literal = opener.node.literal.?[0..opener.num];
        closer.node.literal = closer.node.literal.?[0..closer.num];

        const emph = try Node.create(self.arena_allocator, if (use == 2) .strong else .emph);
        var child = opener.node.next;
        while (child) |c| {
            if (c == closer.node) break;
            const next = c.next;
            c.unlink();
            emph.appendChild(c);
            child = next;
        }
        opener.node.insertAfter(emph);

        // Delimiters between opener and closer can no longer match
        var between = closer.prev;
        while (between) |b| {
            if (b == opener) break;
            const prev = b.prev;
            removeDelimiter(s, b);
            between = prev;
        }

        if (opener.num == 0) {
            opener.node.unlink();
            removeDelimiter(s, opener);
        }
        if (closer.num == 0) {
            const next = closer.next;
            closer.node.unlink();
            removeDelimiter(s, closer);
            return next;
        }
        return closer;
    }

    fn addTextNode(self: *InlineParser, parent: *Node, text: []const u8) !void {
        if (text.len == 0) return;
        const node = try Node.create(self.arena_allocator, .text);
        node.literal = text;
        parent.appendChild(node);
    }


    // Convert line endings to spaces (for code spans)
    // Does NOT collapse multiple spaces - only converts newlines
    fn convertLineEndingsToSpaces(self: *InlineParser, text: []const u8) ![]u8 {
        var result = try std.ArrayList(u8).initCapacity(self.allocator, text.len);
        errdefer result.deinit(self.allocator);

        for (text) |ch| {
            if (ch == '\n' or ch == '\r') {
                try result.append(self.allocator, ' ');
            } else {
                try result.append(self.allocator, ch);
            }
        }

        return result.toOwnedSlice(self.allocator);
    }

    fn collapseWhitespace(self: *InlineParser, text: []const u8) ![]u8 {
        var result = try std.ArrayList(u8).initCapacity(self.allocator, text.len);
        errdefer result.deinit(self.allocator);

        var in_whitespace = false;
        for (text) |ch| {
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
                if (!in_whitespace) {
                    try result.append(self.allocator, ' ');
                    in_whitespace = true;
                }
            } else {
                try result.append(self.allocator, ch);
                in_whitespace = false;
            }
        }

        return result.toOwnedSlice(self.allocator);
    }

    fn isAsciiPunctuation(ch: u8) bool {
        return switch (ch) {
            '!', '"', '#', '$', '%', '&', '\'', '(', ')', '*', '+', ',', '-', '.', '/',
            ':', ';', '<', '=', '>', '?', '@', '[', '\\', ']', '^', '_', '`', '{', '|', '}', '~' => true,
            else => false,
        };
    }

    fn parseAutolink(self: *InlineParser, text: []const u8, pos: usize) !?struct { url: []const u8, len: usize } {
        if (pos >= text.len or text[pos] != '<') return null;

        const i = pos + 1;
        if (i >= text.len) return null;

        // Try to parse as URI autolink
        // Scheme: 2-32 chars of alphanumeric, +, ., -
        var scheme_end: usize = i;
        while (scheme_end < text.len and scheme_end < i + 32) {
            const ch = text[scheme_end];
            if (ch == ':') break;
            if (!isAlphaNumeric(ch) and ch != '+' and ch != '.' and ch != '-') {
                break;
            }
            scheme_end += 1;
        }

        if (scheme_end > i + 1 and scheme_end < i + 33 and scheme_end < text.len and text[scheme_end] == ':') {
            // Valid scheme, now parse the rest of the URI
            var uri_end = scheme_end + 1;
            while (uri_end < text.len) {
                const ch = text[uri_end];
                if (ch == '>') {
                    // Found closing >
                    const url = text[i..uri_end];
                    return .{ .url = try self.arena_allocator.dupe(u8, url), .len = uri_end + 1 - pos };
                }
                if (ch == '<' or ch == ' ' or ch == '\n' or ch == '\r') {
                    // Invalid character in URI
                    return null;
                }
                uri_end += 1;
            }
            return null;
        }

        // Try to parse as email autolink
        // Per spec: one or more chars from specific set, @, one or more label chars
        // Local part: a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-
        // Domain part: a-zA-Z0-9.-_  (must contain at least one .)
        var email_end = i;
        var has_at = false;
        var has_dot_after_at = false;
        var at_pos: usize = 0;

        while (email_end < text.len) {
            const ch = text[email_end];
            if (ch == '>') {
                if (has_at and has_dot_after_at and email_end > i) {
                    // Valid email
                    const email = text[i..email_end];
                    const url = try std.fmt.allocPrint(self.arena_allocator, "mailto:{s}", .{email});
                    return .{ .url = url, .len = email_end + 1 - pos };
                }
                return null;
            }
            if (ch == '@') {
                if (has_at) return null; // Multiple @
                if (email_end == i) return null; // Empty local part
                has_at = true;
                at_pos = email_end;
            } else if (ch == '.') {
                if (has_at) {
                    has_dot_after_at = true;
                }
                // Dots are valid in both parts
            } else if (ch == '<' or ch == ' ' or ch == '\n' or ch == '\r' or ch == '\t') {
                return null;
            } else if (has_at) {
                // Domain part: only alphanumeric, -, _
                if (!isAlphaNumeric(ch) and ch != '-' and ch != '_') {
                    return null;
                }
            } else {
                // Local part: more permissive set
                if (!isAlphaNumeric(ch) and ch != '!' and ch != '#' and ch != '$' and ch != '%' and
                    ch != '&' and ch != '\'' and ch != '*' and ch != '+' and ch != '/' and ch != '=' and
                    ch != '?' and ch != '^' and ch != '_' and ch != '`' and ch != '{' and ch != '|' and
                    ch != '}' and ch != '~' and ch != '-') {
                    return null;
                }
            }
            email_end += 1;
        }

        return null;
    }

    fn parseRawHtml(self: *InlineParser, text: []const u8, pos: usize, memo: *ScanMemo) ?usize {
        _ = self;
        if (pos >= text.len or text[pos] != '<') return null;

        var i = pos + 1;
        if (i >= text.len) return null;

        const ch = text[i];

        // HTML comment
        // Per spec: Valid forms are: <!-->  or  <!--->  or  <!-- text -->
        // where text does not contain -->
        if (ch == '!' and i + 2 < text.len and text[i + 1] == '-' and text[i + 2] == '-') {
            i += 3;

            // Special case: <!--> (empty comment)
            if (i < text.len and text[i] == '>') {
                return i + 1 - pos;
            }

            // Special case: <!---> (comment with single dash)
            if (i + 1 < text.len and text[i] == '-' and text[i + 1] == '>') {
                return i + 2 - pos;
            }

            // General case: <!-- text --> where text doesn't contain -->
            if (memo.no_comment_end) return null;
            if (std.mem.indexOfPos(u8, text, i, "-->")) |e| return e + 3 - pos;
            memo.no_comment_end = true;
            return null;
        }

        // Processing instruction: <?
        if (ch == '?') {
            i += 1;
            // Find closing ?>
            if (memo.no_pi_end) return null;
            if (std.mem.indexOfPos(u8, text, i, "?>")) |e| return e + 2 - pos;
            memo.no_pi_end = true;
            return null;
        }

        // Declaration: <!
        if (ch == '!' and i + 1 < text.len and isUppercaseAlpha(text[i + 1])) {
            i += 1;
            // Find closing >
            if (memo.no_decl_end) return null;
            if (std.mem.indexOfScalarPos(u8, text, i, '>')) |e| return e + 1 - pos;
            memo.no_decl_end = true;
            return null;
        }

        // CDATA: <![CDATA[
        if (ch == '!' and i + 7 < text.len) {
            const cdata = text[i..i + 8];
            if (std.mem.eql(u8, cdata, "![CDATA[")) {
                i += 8;
                // Find closing ]]>
                if (memo.no_cdata_end) return null;
                if (std.mem.indexOfPos(u8, text, i, "]]>")) |e| return e + 3 - pos;
                memo.no_cdata_end = true;
                return null;
            }
        }

        // Closing tag: </
        if (ch == '/') {
            i += 1;
            if (i >= text.len or !isAlpha(text[i])) return null;

            // Skip tag name
            while (i < text.len and (isAlphaNumeric(text[i]) or text[i] == '-')) {
                i += 1;
            }

            // Skip whitespace
            while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n')) {
                i += 1;
            }

            // Must end with >
            if (i < text.len and text[i] == '>') {
                return i + 1 - pos;
            }
            return null;
        }

        // Opening tag or self-closing tag
        if (isAlpha(ch)) {
            // Skip tag name
            while (i < text.len and (isAlphaNumeric(text[i]) or text[i] == '-')) {
                i += 1;
            }

            // Parse attributes
            while (i < text.len) {
                const whitespace_start = i;
                // Skip whitespace
                while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n')) {
                    i += 1;
                }

                if (i >= text.len) return null;

                // Check for end of tag
                if (text[i] == '>') {
                    return i + 1 - pos;
                }

                // Check for self-closing tag
                if (text[i] == '/' and i + 1 < text.len and text[i + 1] == '>') {
                    return i + 2 - pos;
                }

                // If we're about to parse an attribute, we MUST have consumed whitespace
                if (i == whitespace_start) {
                    // No whitespace before attribute - invalid
                    return null;
                }

                // Parse attribute name
                if (!isAlpha(text[i]) and text[i] != '_' and text[i] != ':') {
                    return null;
                }

                while (i < text.len and (isAlphaNumeric(text[i]) or text[i] == '_' or text[i] == ':' or text[i] == '.' or text[i] == '-')) {
                    i += 1;
                }

                if (i >= text.len) return null;

                // Peek ahead for = (with optional whitespace before it)
                var peek = i;
                while (peek < text.len and (text[peek] == ' ' or text[peek] == '\t' or text[peek] == '\n')) {
                    peek += 1;
                }

                // Check for attribute value
                if (peek < text.len and text[peek] == '=') {
                    // Skip whitespace before =
                    i = peek;
                    i += 1; // Skip =

                    // Skip whitespace after =
                    while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n')) {
                        i += 1;
                    }

                    if (i >= text.len) return null;

                    // Parse attribute value
                    if (text[i] == '"' or text[i] == '\'') {
                        const quote = text[i];
                        i += 1;
                        while (i < text.len and text[i] != quote) {
                            // In HTML, backslash before quote is invalid (would prematurely end the value)
                            if (text[i] == '\\' and i + 1 < text.len and text[i + 1] == quote) {
                                return null;
                            }
                            i += 1;
                        }
                        if (i >= text.len) return null;
                        i += 1; // Skip closing quote
                    } else {
                        // Unquoted value
                        while (i < text.len and text[i] != ' ' and text[i] != '\t' and text[i] != '\n' and text[i] != '>' and text[i] != '"' and text[i] != '\'' and text[i] != '=' and text[i] != '<' and text[i] != '`') {
                            i += 1;
                        }
                    }
                }
                // If no =, leave i after attribute name (don't consume whitespace)
                // The loop will consume it at the start of the next iteration
            }
            return null;
        }

        return null;
    }

    fn isAlpha(ch: u8) bool {
        return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z');
    }

    fn isUppercaseAlpha(ch: u8) bool {
        return ch >= 'A' and ch <= 'Z';
    }

    fn isAlphaNumeric(ch: u8) bool {
        return isAlpha(ch) or (ch >= '0' and ch <= '9');
    }

    fn normalizeRefLabel(self: *InlineParser, label: []const u8) ![]u8 {
        var result = try std.ArrayList(u8).initCapacity(self.allocator, label.len);
        errdefer result.deinit(self.allocator);

        var in_whitespace = false;
        var i: usize = 0;
        while (i < label.len) {
            const ch = label[i];

            // According to CommonMark spec, backslash escapes are NOT processed during label normalization
            // Only case-folding, whitespace collapsing, and trimming are performed

            if (ch == ' ' or ch == '\t' or ch == '\n') {
                if (!in_whitespace) {
                    try result.append(self.allocator, ' ');
                    in_whitespace = true;
                }
                i += 1;
            } else if (ch < 128) {
                // ASCII character - simple case folding
                try result.append(self.allocator, std.ascii.toLower(ch));
                in_whitespace = false;
                i += 1;
            } else {
                // Multi-byte UTF-8 character - handle Unicode case-folding
                // Handle special cases that expand when case-folded

                // Check for Latin Capital Letter Sharp S (U+1E9E: ẞ) - case-folds to "ss"
                // UTF-8 encoding: 0xE1 0xBA 0x9E
                if (i + 2 < label.len and label[i] == 0xE1 and label[i+1] == 0xBA and label[i+2] == 0x9E) {
                    try result.append(self.allocator, 's');
                    try result.append(self.allocator, 's');
                    in_whitespace = false;
                    i += 3;
                    continue;
                }

                // Check for Latin Small Letter Sharp S (U+00DF: ß) - case-folds to "ss"
                // UTF-8 encoding: 0xC3 0x9F
                if (i + 1 < label.len and label[i] == 0xC3 and label[i+1] == 0x9F) {
                    try result.append(self.allocator, 's');
                    try result.append(self.allocator, 's');
                    in_whitespace = false;
                    i += 2;
                    continue;
                }

                // For other multi-byte characters, decode and apply case-folding
                const bytes_len = std.unicode.utf8ByteSequenceLength(ch) catch {
                    // Invalid UTF-8, just copy the byte
                    try result.append(self.allocator, ch);
                    in_whitespace = false;
                    i += 1;
                    continue;
                };

                if (i + bytes_len > label.len) {
                    // Incomplete UTF-8 sequence, just copy the byte
                    try result.append(self.allocator, ch);
                    in_whitespace = false;
                    i += 1;
                    continue;
                }

                const codepoint = std.unicode.utf8Decode(label[i..i+bytes_len]) catch {
                    // Invalid UTF-8, just copy the bytes
                    try result.appendSlice(self.allocator, label[i..i+bytes_len]);
                    in_whitespace = false;
                    i += bytes_len;
                    continue;
                };

                // Simple Unicode case-folding: convert to uppercase then to lowercase
                // This handles most cases correctly
                const upper = unicodeToUpper(codepoint);
                const lower = unicodeToLower(upper);

                // Encode back to UTF-8
                var utf8_buf: [4]u8 = undefined;
                const utf8_len = std.unicode.utf8Encode(lower, &utf8_buf) catch {
                    // If encoding fails, use original bytes
                    try result.appendSlice(self.allocator, label[i..i+bytes_len]);
                    in_whitespace = false;
                    i += bytes_len;
                    continue;
                };
                try result.appendSlice(self.allocator, utf8_buf[0..utf8_len]);
                in_whitespace = false;
                i += bytes_len;
            }
        }

        // Trim
        var s = result.items;
        var start: usize = 0;
        while (start < s.len and s[start] == ' ') {
            start += 1;
        }
        var end: usize = s.len;
        while (end > start and s[end - 1] == ' ') {
            end -= 1;
        }

        if (start > 0 or end < s.len) {
            const trimmed = try self.allocator.dupe(u8, s[start..end]);
            result.deinit(self.allocator);
            return trimmed;
        }

        return result.toOwnedSlice(self.allocator);
    }

    // Simple Unicode uppercase conversion (handles common cases)
    fn unicodeToUpper(codepoint: u21) u21 {
        // ASCII range
        if (codepoint >= 'a' and codepoint <= 'z') {
            return codepoint - 32;
        }
        // Latin-1 Supplement (common accented characters)
        if (codepoint >= 0xE0 and codepoint <= 0xFE and codepoint != 0xF7) {
            return codepoint - 32;
        }
        // Greek lowercase to uppercase (U+03B1-U+03C9 -> U+0391-U+03A9)
        if (codepoint >= 0x03B1 and codepoint <= 0x03C9) {
            return codepoint - 0x20;
        }
        return codepoint;
    }

    // Simple Unicode lowercase conversion (handles common cases)
    fn unicodeToLower(codepoint: u21) u21 {
        // ASCII range
        if (codepoint >= 'A' and codepoint <= 'Z') {
            return codepoint + 32;
        }
        // Latin-1 Supplement (common accented characters)
        if (codepoint >= 0xC0 and codepoint <= 0xDE and codepoint != 0xD7) {
            return codepoint + 32;
        }
        // Greek uppercase to lowercase (U+0391-U+03A9 -> U+03B1-U+03C9)
        if (codepoint >= 0x0391 and codepoint <= 0x03A9) {
            return codepoint + 0x20;
        }
        return codepoint;
    }

    fn processEscapes(self: *InlineParser, text: []const u8) ![]const u8 {
        var result = try std.ArrayList(u8).initCapacity(self.allocator, text.len);
        errdefer result.deinit(self.allocator);

        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\' and i + 1 < text.len) {
                const next = text[i + 1];
                if (scanner.isAsciiPunctuation(next)) {
                    try result.append(self.allocator, next);
                    i += 1; // Skip the escaped character
                    continue;
                }
            }
            try result.append(self.allocator, text[i]);
        }

        return result.toOwnedSlice(self.allocator);
    }

    // Process both backslash escapes and HTML entities in a string
    // Used for URLs and titles in links/images
    fn processEscapesAndEntities(self: *InlineParser, text: []const u8) ![]const u8 {
        var result = try std.ArrayList(u8).initCapacity(self.allocator, text.len);
        errdefer result.deinit(self.allocator);

        var i: usize = 0;
        while (i < text.len) {
            // Process backslash escapes first
            if (text[i] == '\\' and i + 1 < text.len and scanner.isAsciiPunctuation(text[i + 1])) {
                try result.append(self.allocator, text[i + 1]);
                i += 2;
                continue;
            }

            // Process HTML entities
            if (text[i] == '&') {
                if (entities.decodeEntity(text, i)) |decoded| {
                    try result.appendSlice(self.allocator, decoded.str);
                    i += decoded.len;
                    continue;
                }
            }

            try result.append(self.allocator, text[i]);
            i += 1;
        }

        return result.toOwnedSlice(self.allocator);
    }
};
