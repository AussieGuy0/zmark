const std = @import("std");
const Parser = @import("parser.zig").Parser;
const HtmlRenderer = @import("html.zig").HtmlRenderer;
const CommonMarkRenderer = @import("commonmark.zig").CommonMarkRenderer;

const Format = enum { html, commonmark };

pub fn main(init: std.process.Init) !void {
    // `init.gpa` leak-checks in Debug/ReleaseSafe and is a fast
    // general-purpose allocator otherwise.
    const allocator = init.gpa;
    const io = init.io;

    // Parse command line arguments
    var args = init.minimal.args.iterate();
    defer args.deinit();

    _ = args.skip(); // Skip program name

    var unsafe_mode = false;
    var smart_mode = false;
    var format: Format = .html;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--to")) {
            const name = args.next() orelse {
                try fail(io, "zmark: " ++ "-t needs a format (html or commonmark)\n");
            };
            format = std.meta.stringToEnum(Format, name) orelse {
                try fail(io, "zmark: unknown format; use html or commonmark\n");
            };
        } else if (std.mem.eql(u8, arg, "--unsafe")) {
            unsafe_mode = true;
        } else if (std.mem.eql(u8, arg, "--smart")) {
            smart_mode = true;
        } else if (std.mem.eql(u8, arg, "--help")) {
            try printHelp(io);
            return;
        } else if (std.mem.eql(u8, arg, "--version")) {
            try printVersion(io);
            return;
        }
    }

    // Read input from stdin
    var read_buffer: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &read_buffer);
    const input = try stdin_reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(input);

    // Parse markdown
    var parser = try Parser.initWithOptions(allocator, .{ .smart = smart_mode });
    defer parser.deinit();

    const ast = try parser.parse(input);

    const output = switch (format) {
        .html => blk: {
            var renderer = try HtmlRenderer.initWithOptions(allocator, .{ .unsafe = unsafe_mode });
            defer renderer.deinit();
            break :blk try renderer.render(ast);
        },
        .commonmark => blk: {
            var renderer = CommonMarkRenderer.init(allocator, .{ .smart = smart_mode });
            defer renderer.deinit();
            break :blk try renderer.render(ast);
        },
    };
    defer allocator.free(output);

    try std.Io.File.stdout().writeStreamingAll(io, output);
}

fn fail(io: std.Io, msg: []const u8) !noreturn {
    try std.Io.File.stderr().writeStreamingAll(io, msg);
    std.process.exit(1);
}

fn printHelp(io: std.Io) !void {
    const msg =
        \\zmark - CommonMark parser in Zig
        \\
        \\Usage: zmark [OPTIONS]
        \\
        \\Options:
        \\  --help     Show this help message
        \\  --version  Show version information
        \\  --unsafe   Render raw HTML and dangerous links (javascript: etc.)
        \\             as written. By default they are omitted.
        \\  -t, --to FORMAT
        \\             Output format: html (default) or commonmark
        \\  --smart    Use smart punctuation: curly quotes, en/em dashes
        \\             for -- and ---, and an ellipsis for ...
        \\
        \\Reads markdown from stdin and writes the output to stdout.
        \\
    ;
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

fn printVersion(io: std.Io) !void {
    try std.Io.File.stdout().writeStreamingAll(io, "zmark 0.1.0\n");
}
