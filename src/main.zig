const std = @import("std");
const Parser = @import("parser.zig").Parser;
const HtmlRenderer = @import("html.zig").HtmlRenderer;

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
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--unsafe")) {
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

    // Render HTML
    var renderer = try HtmlRenderer.initWithOptions(allocator, .{ .unsafe = unsafe_mode });
    defer renderer.deinit();

    const html = try renderer.render(ast);
    defer allocator.free(html);

    // Write output to stdout
    try std.Io.File.stdout().writeStreamingAll(io, html);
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
        \\  --smart    Use smart punctuation: curly quotes, en/em dashes
        \\             for -- and ---, and an ellipsis for ...
        \\
        \\Reads markdown from stdin and writes HTML to stdout.
        \\
    ;
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

fn printVersion(io: std.Io) !void {
    try std.Io.File.stdout().writeStreamingAll(io, "zmark 0.1.0\n");
}
