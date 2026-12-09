const std = @import("std");
const Node = @import("node.zig").Node;
const NodeType = @import("node.zig").NodeType;

pub const HtmlRenderer = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator) !HtmlRenderer {
        return HtmlRenderer{
            .allocator = allocator,
            .buffer = try std.ArrayList(u8).initCapacity(allocator, 4096),
        };
    }

    pub fn deinit(self: *HtmlRenderer) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn render(self: *HtmlRenderer, root: *Node) ![]u8 {
        try self.renderTree(root);
        return self.buffer.toOwnedSlice(self.allocator);
    }

    /// Walks the tree iteratively (no recursion) so that deeply nested
    /// documents can't overflow the stack.
    fn renderTree(self: *HtmlRenderer, root: *Node) !void {
        var node = root;
        var entering = true;
        while (true) {
            if (entering) {
                if (try self.enterNode(node)) {
                    if (node.first_child) |c| {
                        node = c;
                        continue;
                    }
                    try self.exitNode(node);
                }
            } else {
                try self.exitNode(node);
            }

            if (node == root) break;
            if (node.next) |n| {
                node = n;
                entering = true;
            } else {
                node = node.parent.?;
                entering = false;
            }
        }
    }

    const ParagraphMode = enum {
        /// Render nothing at all
        skip,
        /// Only child of a tight list item: children only, no tags or newline
        bare,
        /// Direct child of a tight list item: children followed by a newline
        tight,
        /// <p>children</p>
        normal,
    };

    fn paragraphMode(node: *Node) ParagraphMode {
        const parent = node.parent;
        const in_tight_item = if (parent) |p|
            p.type == .list_item and
                if (p.parent) |list| list.type == .list and list.list_data != null and list.list_data.?.tight else false
        else
            false;

        if (in_tight_item and node.prev == null and node.next == null) return .bare;

        // Check if paragraph is empty (only whitespace text nodes and breaks)
        var has_content = false;
        var child_check = node.first_child;
        while (child_check) |c| : (child_check = c.next) {
            if (c.type == .text) {
                if (c.literal) |lit| {
                    if (std.mem.indexOfNone(u8, lit, " \t\n\r") != null) has_content = true;
                }
            } else if (c.type != .softbreak and c.type != .linebreak) {
                has_content = true;
            }
            if (has_content) break;
        }

        if (!has_content) return .skip;
        return if (in_tight_item) .tight else .normal;
    }

    /// Emits the opening part of a node. Returns true if its children should
    /// be rendered (followed by exitNode), false if the node is fully handled.
    fn enterNode(self: *HtmlRenderer, node: *Node) !bool {
        switch (node.type) {
            .document => return true,
            .paragraph => switch (paragraphMode(node)) {
                .skip => return false,
                .bare, .tight => return true,
                .normal => {
                    try self.buffer.appendSlice(self.allocator, "<p>");
                    return true;
                },
            },
            .heading => {
                try self.buffer.writer(self.allocator).print("<h{d}>", .{node.heading_level});
                return true;
            },
            .text => {
                if (node.literal) |lit| {
                    try self.escapeHtml(lit);
                }
            },
            .thematic_break => {
                try self.buffer.appendSlice(self.allocator, "<hr />\n");
            },
            .code_block => {
                try self.buffer.appendSlice(self.allocator, "<pre><code");
                if (node.code_info) |info| {
                    if (info.len > 0) {
                        // Extract first word for language class
                        var lang = info;
                        var space_idx: usize = 0;
                        for (info, 0..) |ch, i| {
                            if (ch == ' ' or ch == '\t') {
                                space_idx = i;
                                break;
                            }
                        }
                        if (space_idx > 0) {
                            lang = info[0..space_idx];
                        }

                        try self.buffer.appendSlice(self.allocator, " class=\"language-");
                        try self.escapeHtml(lang);
                        try self.buffer.appendSlice(self.allocator, "\"");
                    }
                }
                try self.buffer.appendSlice(self.allocator, ">");
                if (node.literal) |lit| {
                    try self.escapeHtml(lit);
                    // Code blocks always end with a newline
                    if (lit.len > 0) {
                        try self.buffer.appendSlice(self.allocator, "\n");
                    }
                }
                try self.buffer.appendSlice(self.allocator, "</code></pre>\n");
            },
            .block_quote => {
                try self.buffer.appendSlice(self.allocator, "<blockquote>\n");
                return true;
            },
            .list => {
                const list_data = node.list_data orelse return error.MissingListData;
                if (list_data.type == .ordered) {
                    if (list_data.start != 1) {
                        try self.buffer.writer(self.allocator).print("<ol start=\"{d}\">\n", .{list_data.start});
                    } else {
                        try self.buffer.appendSlice(self.allocator, "<ol>\n");
                    }
                } else {
                    try self.buffer.appendSlice(self.allocator, "<ul>\n");
                }
                return true;
            },
            .list_item => {
                try self.buffer.appendSlice(self.allocator, "<li>");
                return true;
            },
            .emph => {
                try self.buffer.appendSlice(self.allocator, "<em>");
                return true;
            },
            .strong => {
                try self.buffer.appendSlice(self.allocator, "<strong>");
                return true;
            },
            .link => {
                try self.buffer.appendSlice(self.allocator, "<a href=\"");
                if (node.link_url) |url| {
                    try self.encodeUrl(url);
                }
                try self.buffer.appendSlice(self.allocator, "\"");
                if (node.link_title) |title| {
                    try self.buffer.appendSlice(self.allocator, " title=\"");
                    try self.escapeHtml(title);
                    try self.buffer.appendSlice(self.allocator, "\"");
                }
                try self.buffer.appendSlice(self.allocator, ">");
                return true;
            },
            .image => {
                try self.buffer.appendSlice(self.allocator, "<img src=\"");
                if (node.link_url) |url| {
                    try self.encodeUrl(url);
                }
                try self.buffer.appendSlice(self.allocator, "\" alt=\"");
                // Render alt text from children (as plain text, not HTML)
                try self.renderAltText(node);
                try self.buffer.appendSlice(self.allocator, "\"");
                if (node.link_title) |title| {
                    try self.buffer.appendSlice(self.allocator, " title=\"");
                    try self.escapeHtml(title);
                    try self.buffer.appendSlice(self.allocator, "\"");
                }
                try self.buffer.appendSlice(self.allocator, " />");
            },
            .code => {
                try self.buffer.appendSlice(self.allocator, "<code>");
                if (node.literal) |lit| {
                    try self.escapeHtml(lit);
                }
                try self.buffer.appendSlice(self.allocator, "</code>");
            },
            .linebreak => {
                try self.buffer.appendSlice(self.allocator, "<br />\n");
            },
            .softbreak => {
                try self.buffer.appendSlice(self.allocator, "\n");
            },
            .html_block => {
                if (node.literal) |lit| {
                    try self.buffer.appendSlice(self.allocator, lit);
                }
                // HTML blocks should end with a newline
                try self.buffer.append(self.allocator, '\n');
            },
            .html_inline => {
                if (node.literal) |lit| {
                    try self.buffer.appendSlice(self.allocator, lit);
                }
            },
        }
        return false;
    }

    /// Emits the closing part of a node whose enterNode returned true.
    fn exitNode(self: *HtmlRenderer, node: *Node) !void {
        switch (node.type) {
            .paragraph => switch (paragraphMode(node)) {
                .skip, .bare => {},
                .tight => try self.buffer.appendSlice(self.allocator, "\n"),
                .normal => try self.buffer.appendSlice(self.allocator, "</p>\n"),
            },
            .heading => try self.buffer.writer(self.allocator).print("</h{d}>\n", .{node.heading_level}),
            .block_quote => try self.buffer.appendSlice(self.allocator, "</blockquote>\n"),
            .list => {
                const list_data = node.list_data orelse return error.MissingListData;
                try self.buffer.appendSlice(self.allocator, if (list_data.type == .ordered) "</ol>\n" else "</ul>\n");
            },
            .list_item => try self.buffer.appendSlice(self.allocator, "</li>\n"),
            .emph => try self.buffer.appendSlice(self.allocator, "</em>"),
            .strong => try self.buffer.appendSlice(self.allocator, "</strong>"),
            .link => try self.buffer.appendSlice(self.allocator, "</a>"),
            else => {},
        }
    }

    fn escapeHtml(self: *HtmlRenderer, s: []const u8) !void {
        for (s) |ch| {
            switch (ch) {
                '&' => try self.buffer.appendSlice(self.allocator,"&amp;"),
                '<' => try self.buffer.appendSlice(self.allocator,"&lt;"),
                '>' => try self.buffer.appendSlice(self.allocator,"&gt;"),
                '"' => try self.buffer.appendSlice(self.allocator,"&quot;"),
                else => try self.buffer.append(self.allocator,ch),
            }
        }
    }

    fn encodeUrl(self: *HtmlRenderer, s: []const u8) !void {
        for (s) |ch| {
            // HTML special characters use HTML entities in href attribute
            if (ch == '&') {
                try self.buffer.appendSlice(self.allocator,"&amp;");
            } else if (ch >= 0x80 or // Non-ASCII (UTF-8 continuation bytes)
                       ch <= 0x20 or // Control chars and space
                       ch == '<' or ch == '>' or ch == '"' or ch == '\\' or
                       ch == '[' or ch == ']' or
                       ch == '{' or ch == '}' or ch == '|' or ch == '^' or ch == '`')
            {
                // Percent-encode other special chars
                const hex = "0123456789ABCDEF";
                try self.buffer.append(self.allocator,'%');
                try self.buffer.append(self.allocator,hex[ch >> 4]);
                try self.buffer.append(self.allocator,hex[ch & 0x0F]);
            } else {
                try self.buffer.append(self.allocator,ch);
            }
        }
    }

    /// Renders the plain-text alt text of an image's descendants, iteratively.
    fn renderAltText(self: *HtmlRenderer, image: *Node) !void {
        var it = image.descendants();
        while (it.next()) |node| {
            switch (node.type) {
                .text, .code => {
                    if (node.literal) |lit| {
                        try self.escapeHtml(lit);
                    }
                },
                .linebreak, .softbreak => {
                    try self.buffer.append(self.allocator, ' ');
                },
                else => {},
            }
        }
    }
};

test "html renderer basic" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const root = try Node.create(arena.allocator(), .document);
    const para = try Node.create(arena.allocator(), .paragraph);
    const text = try Node.create(arena.allocator(), .text);
    text.literal = "Hello World";

    root.appendChild(para);
    para.appendChild(text);

    var renderer = try HtmlRenderer.init(allocator);
    defer renderer.deinit();

    const html = try renderer.render(root);
    defer allocator.free(html);

    try std.testing.expectEqualStrings("<p>Hello World</p>\n", html);
}
