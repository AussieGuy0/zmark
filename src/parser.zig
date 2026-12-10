const std = @import("std");
const Node = @import("node.zig").Node;
const NodeType = @import("node.zig").NodeType;
const RefDef = @import("node.zig").RefDef;
const Scanner = @import("scanner.zig").Scanner;
const BlockParser = @import("blocks.zig").BlockParser;
const InlineParser = @import("inlines.zig").InlineParser;

// Re-export for library usage
pub const html = @import("html.zig");
pub const commonmark = @import("commonmark.zig");
pub const node = @import("node.zig");

pub const Options = struct {
    /// Smart punctuation, as cmark's `--smart`: straight quotes become
    /// curly quotes, `--` and `---` become en and em dashes, and `...`
    /// becomes an ellipsis.
    smart: bool = false,
};

pub const Parser = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    root: *Node,
    options: Options,

    pub fn init(allocator: std.mem.Allocator) !Parser {
        return initWithOptions(allocator, .{});
    }

    pub fn initWithOptions(allocator: std.mem.Allocator, options: Options) !Parser {
        var arena = std.heap.ArenaAllocator.init(allocator);
        const arena_allocator = arena.allocator();

        const root = try Node.create(arena_allocator, .document);

        return Parser{
            .allocator = allocator,
            .arena = arena,
            .root = root,
            .options = options,
        };
    }

    pub fn deinit(self: *Parser) void {
        self.arena.deinit();
    }

    pub fn parse(self: *Parser, input: []const u8) !*Node {
        // Parse block structure
        const arena_allocator = self.arena.allocator();
        var block_parser = try BlockParser.init(self.allocator, arena_allocator, self.root);
        defer block_parser.deinit();

        // A UTF-8 byte order mark at the start isn't content
        const unmarked = if (std.mem.startsWith(u8, input, "\u{FEFF}")) input[3..] else input;

        // Spec 2.3: U+0000 must be replaced with U+FFFD.
        const source = if (std.mem.indexOfScalar(u8, unmarked, 0) == null)
            unmarked
        else
            try std.mem.replaceOwned(u8, arena_allocator, unmarked, "\x00", "\u{FFFD}");

        try block_parser.parse(source);

        // Parse inline content
        var inline_parser = InlineParser.init(self.allocator, arena_allocator, &block_parser.refmap);
        inline_parser.smart = self.options.smart;
        try inline_parser.processInlines(self.root);

        return self.root;
    }
};

test "parser replaces NUL with U+FFFD" {
    const allocator = std.testing.allocator;
    var parser = try Parser.init(allocator);
    defer parser.deinit();

    const result = try parser.parse("a\x00b");
    const para = result.first_child.?;
    const text = para.first_child.?;
    try std.testing.expectEqualStrings("a\u{FFFD}b", text.literal.?);
}

fn renderSmart(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var parser = try Parser.initWithOptions(allocator, .{ .smart = true });
    defer parser.deinit();
    var renderer = try html.HtmlRenderer.init(allocator);
    defer renderer.deinit();
    return renderer.render(try parser.parse(input));
}

test "smart punctuation" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "\"Hi,\" she said -- 'twas... odd.", "<p>\u{201C}Hi,\u{201D} she said \u{2013} \u{2019}twas\u{2026} odd.</p>\n" },
        .{ "a---b----c", "<p>a\u{2014}b\u{2013}\u{2013}c</p>\n" },
        .{ "*\"a\"* \\'b\\'", "<p><em>\u{201C}a\u{201D}</em> 'b'</p>\n" },
    };
    for (cases) |c| {
        const out = try renderSmart(allocator, c[0]);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(c[1], out);
    }

    // Off by default
    var parser = try Parser.init(allocator);
    defer parser.deinit();
    var renderer = try html.HtmlRenderer.init(allocator);
    defer renderer.deinit();
    const out = try renderer.render(try parser.parse("'a' -- b..."));
    defer allocator.free(out);
    try std.testing.expectEqualStrings("<p>'a' -- b...</p>\n", out);
}

test {
    _ = commonmark;
}

test "parser basic" {
    const allocator = std.testing.allocator;
    var parser = try Parser.init(allocator);
    defer parser.deinit();

    const result = try parser.parse("# Hello World");
    try std.testing.expectEqual(NodeType.document, result.type);
}
