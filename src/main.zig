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
    var heading_ids = false;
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
        } else if (std.mem.eql(u8, arg, "--heading-ids")) {
            heading_ids = true;
        } else if (std.mem.eql(u8, arg, "--help")) {
            try printHelp(io);
            return;
        } else if (std.mem.eql(u8, arg, "--version")) {
            try printVersion(io);
            return;
        }
    }

    var input_list = try readInput(allocator, io);
    defer input_list.deinit(allocator);
    const input = input_list.items;

    // Parse markdown
    var parser = try Parser.initWithOptions(allocator, .{ .smart = smart_mode });
    defer parser.deinit();

    const ast = try parser.parse(input);

    // Stream the output rather than building it all in memory
    var write_buffer: [1 << 16]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &write_buffer);
    const out = &stdout_writer.interface;
    switch (format) {
        .html => {
            var renderer = try HtmlRenderer.initWithOptions(allocator, .{ .unsafe = unsafe_mode, .heading_ids = heading_ids });
            defer renderer.deinit();
            try renderer.renderToWriter(ast, out);
        },
        .commonmark => {
            var renderer = CommonMarkRenderer.init(allocator, .{ .smart = smart_mode });
            defer renderer.deinit();
            try renderer.renderToWriter(ast, out);
        },
    }
    try out.flush();
}

// Reads all of stdin. When it's a file, the buffer is sized up front so
// it's neither grown by copying nor left larger than needed.
fn readInput(allocator: std.mem.Allocator, io: std.Io) !std.ArrayList(u8) {
    const stdin = std.Io.File.stdin();
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    const size_hint: usize = if (stdin.stat(io)) |st|
        (if (st.kind == .file) @intCast(st.size) else 0)
    else |_|
        0;
    // One byte spare, so reading a file of the expected size reaches its
    // end without growing the buffer
    try list.ensureTotalCapacityPrecise(allocator, size_hint + 1);
    while (true) {
        if (list.unusedCapacitySlice().len == 0) {
            try list.ensureUnusedCapacity(allocator, @max(1 << 16, list.items.len));
        }
        const n = stdin.readStreaming(io, &.{list.unusedCapacitySlice()}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        list.items.len += n;
    }
    return list;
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
        \\  --heading-ids
        \\             Give headings GitHub-style ids, e.g. <h2 id="intro">
        \\
        \\Reads markdown from stdin and writes the output to stdout.
        \\
    ;
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

fn printVersion(io: std.Io) !void {
    try std.Io.File.stdout().writeStreamingAll(io, "zmark 0.1.0\n");
}
