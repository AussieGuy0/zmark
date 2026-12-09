const std = @import("std");

pub const NodeType = enum {
    // Block nodes
    document,
    block_quote,
    list,
    list_item,
    code_block,
    html_block,
    paragraph,
    heading,
    thematic_break,

    // Inline nodes
    text,
    softbreak,
    linebreak,
    code,
    html_inline,
    emph,
    strong,
    link,
    image,
};

pub const ListType = enum {
    bullet,
    ordered,
};

pub const ListData = struct {
    type: ListType,
    tight: bool,
    bullet_char: u8, // '-', '+', '*'
    delimiter: u8, // '.' or ')'
    start: u32, // Starting number for ordered lists
    padding: u32, // Spaces after marker
};

pub const RefDef = struct {
    url: []const u8,
    title: ?[]const u8,
};

/// Attributes of block nodes, kept apart from Node so the far more numerous
/// inline nodes stay small
pub const BlockInfo = struct {
    heading_level: u8 = 0,
    list_data: ?ListData = null,
    code_info: ?[]const u8 = null, // Info string of a fenced code block

    // List item content indentation (spaces needed for content to be part of item)
    indent: usize = 0,
    // Track if list item is empty (has no content on first line)
    is_empty_item: bool = false,
    // Track if we've seen a blank line after this list item started
    seen_blank_after_item: bool = false,
    // Track if this list item had trailing blank lines (for loose list detection)
    has_trailing_blank: bool = false,

    // Ancestor info, maintained when a node is attached to a parent so the
    // block parser can answer these questions without walking up the tree.
    // Depth below the root (root is 0)
    depth: usize = 0,
    // Nearest block quote among this node and its ancestors
    nearest_block_quote: ?*Node = null,
    // Set once the block parser has marked every list item from here up to
    // the root as having a trailing blank line
    trailing_blank_marked_up: bool = false,

    // Source lines
    start_line: usize = 0,
    end_line: usize = 0,
};

/// Destination and title of a link or image
pub const LinkInfo = struct {
    url: ?[]const u8 = null,
    title: ?[]const u8 = null,
};

pub const Node = struct {
    type: NodeType,

    // Tree structure
    parent: ?*Node = null,
    first_child: ?*Node = null,
    last_child: ?*Node = null,
    prev: ?*Node = null,
    next: ?*Node = null,

    // Content
    literal: ?[]const u8 = null,

    // Attributes for blocks, links and images (see blk and lnk)
    ext: Ext = .{ .none = {} },

    const Ext = union {
        none: void,
        block: *BlockInfo,
        link: *LinkInfo,
    };

    pub fn isBlock(t: NodeType) bool {
        return @intFromEnum(t) <= @intFromEnum(NodeType.thematic_break);
    }

    /// Creates a node. Block, link and image nodes get their attributes in
    /// the same allocation.
    pub fn create(allocator: std.mem.Allocator, node_type: NodeType) !*Node {
        if (isBlock(node_type)) {
            const B = struct { node: Node, info: BlockInfo };
            const b = try allocator.create(B);
            b.* = .{ .node = .{ .type = node_type }, .info = .{} };
            b.node.ext = .{ .block = &b.info };
            return &b.node;
        }
        if (node_type == .link or node_type == .image) {
            const L = struct { node: Node, info: LinkInfo };
            const l = try allocator.create(L);
            l.* = .{ .node = .{ .type = node_type }, .info = .{} };
            l.node.ext = .{ .link = &l.info };
            return &l.node;
        }
        const node = try allocator.create(Node);
        node.* = .{ .type = node_type };
        return node;
    }

    /// Attributes of a block node
    pub inline fn blk(self: *const Node) *BlockInfo {
        return self.ext.block;
    }

    /// Destination and title of a link or image node
    pub inline fn lnk(self: *const Node) *LinkInfo {
        return self.ext.link;
    }

    fn setParent(self: *Node, parent: ?*Node) void {
        self.parent = parent;
        const p = parent orelse return;
        // Ancestor info only matters for blocks, whose parents are blocks
        if (!isBlock(self.type)) return;
        const info = self.blk();
        const pinfo = p.blk();
        info.depth = pinfo.depth + 1;
        info.nearest_block_quote = if (self.type == .block_quote) self else pinfo.nearest_block_quote;
    }

    pub fn appendChild(self: *Node, child: *Node) void {
        child.setParent(self);
        if (self.last_child) |last| {
            last.next = child;
            child.prev = last;
            self.last_child = child;
        } else {
            self.first_child = child;
            self.last_child = child;
        }
    }

    pub fn insertAfter(self: *Node, sibling: *Node) void {
        sibling.next = self.next;
        sibling.prev = self;
        if (self.next) |next| {
            next.prev = sibling;
        } else if (self.parent) |parent| {
            parent.last_child = sibling;
        }
        self.next = sibling;
        sibling.setParent(self.parent);
    }

    pub fn insertBefore(self: *Node, sibling: *Node) void {
        sibling.prev = self.prev;
        sibling.next = self;
        if (self.prev) |prev| {
            prev.next = sibling;
        } else if (self.parent) |parent| {
            parent.first_child = sibling;
        }
        self.prev = sibling;
        sibling.setParent(self.parent);
    }

    pub fn unlink(self: *Node) void {
        if (self.prev) |prev| {
            prev.next = self.next;
        } else if (self.parent) |parent| {
            parent.first_child = self.next;
        }

        if (self.next) |next| {
            next.prev = self.prev;
        } else if (self.parent) |parent| {
            parent.last_child = self.prev;
        }

        self.parent = null;
        self.next = null;
        self.prev = null;
    }

    /// Iterator over all descendants of a node in document (pre-order)
    /// order, excluding the node itself. Uses no recursion or allocation.
    pub const DescendantIterator = struct {
        root: *Node,
        current: ?*Node,

        pub fn next(self: *DescendantIterator) ?*Node {
            const node = self.current orelse return null;
            self.current = nextPreorder(node, self.root);
            return node;
        }
    };

    pub fn descendants(self: *Node) DescendantIterator {
        return .{ .root = self, .current = self.first_child };
    }

    /// The node after `node` in a pre-order walk of `root`'s subtree, or null.
    pub fn nextPreorder(node: *Node, root: *Node) ?*Node {
        if (node.first_child) |c| return c;
        var n = node;
        while (n != root) {
            if (n.next) |sib| return sib;
            n = n.parent orelse return null;
        }
        return null;
    }

    pub fn isContainer(self: *Node) bool {
        return switch (self.type) {
            .document, .block_quote, .list, .list_item => true,
            else => false,
        };
    }

    pub fn canContain(self: *Node, child_type: NodeType) bool {
        return switch (self.type) {
            .document => switch (child_type) {
                .block_quote, .list, .code_block, .html_block,
                .paragraph, .heading, .thematic_break => true,
                else => false,
            },
            .block_quote => switch (child_type) {
                .block_quote, .list, .code_block, .html_block,
                .paragraph, .heading, .thematic_break => true,
                else => false,
            },
            .list => child_type == .list_item,
            .list_item => switch (child_type) {
                .block_quote, .list, .code_block, .html_block,
                .paragraph, .heading, .thematic_break => true,
                else => false,
            },
            .paragraph, .heading => switch (child_type) {
                .text, .softbreak, .linebreak, .code, .html_inline,
                .emph, .strong, .link, .image => true,
                else => false,
            },
            .emph, .strong, .link, .image => switch (child_type) {
                .text, .softbreak, .linebreak, .code, .html_inline,
                .emph, .strong, .link, .image => true,
                else => false,
            },
            else => false,
        };
    }
};
