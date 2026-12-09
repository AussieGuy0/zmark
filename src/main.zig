const std = @import("std");
const builtin = @import("builtin");
const Parser = @import("parser.zig").Parser;
const HtmlRenderer = @import("html.zig").HtmlRenderer;

pub fn main() !void {
    // Leak-checking allocator in safe builds; a fast one otherwise (the
    // debug allocator maps and unmaps pages constantly on large inputs)
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    const allocator, const is_debug = switch (builtin.mode) {
        .Debug, .ReleaseSafe => .{ debug_allocator.allocator(), true },
        .ReleaseFast, .ReleaseSmall => .{ std.heap.smp_allocator, false },
    };
    defer if (is_debug) {
        _ = debug_allocator.deinit();
    };

    // Parse command line arguments
    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();

    _ = args.skip(); // Skip program name

    var unsafe_mode = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--unsafe")) {
            unsafe_mode = true;
        } else if (std.mem.eql(u8, arg, "--help")) {
            try printHelp();
            return;
        } else if (std.mem.eql(u8, arg, "--version")) {
            try printVersion();
            return;
        }
    }

    // Read input from stdin
    var input_list = try std.ArrayList(u8).initCapacity(allocator, 4096);
    defer input_list.deinit(allocator);

    var buffer: [4096]u8 = undefined;
    while (true) {
        const n = try std.posix.read(std.posix.STDIN_FILENO, &buffer);
        if (n == 0) break;
        try input_list.appendSlice(allocator, buffer[0..n]);
    }

    const input = try input_list.toOwnedSlice(allocator);
    defer allocator.free(input);

    // Parse markdown
    var parser = try Parser.init(allocator);
    defer parser.deinit();

    const ast = try parser.parse(input);

    // Render HTML
    var renderer = try HtmlRenderer.initWithOptions(allocator, .{ .unsafe = unsafe_mode });
    defer renderer.deinit();

    const html = try renderer.render(ast);
    defer allocator.free(html);

    // Write output to stdout
    _ = try std.posix.write(std.posix.STDOUT_FILENO, html);
}

fn printHelp() !void {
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
        \\
        \\Reads markdown from stdin and writes HTML to stdout.
        \\
    ;
    _ = try std.posix.write(std.posix.STDOUT_FILENO, msg);
}

fn printVersion() !void {
    _ = try std.posix.write(std.posix.STDOUT_FILENO, "zmark 0.1.0\n");
}
