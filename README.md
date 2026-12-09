# ZMark

A pure Zig CommonMark-compliant markdown parser.

## Features
- Pure Zig implementation with no C dependencies
- CommonMark 0.31.2 specification compliance (passes all 652 spec examples)
- Linear-time parsing that handles cmark's pathological inputs (deep nesting, unmatched delimiters) without stack overflows
- Optional smart punctuation (curly quotes, en/em dashes, ellipses), as cmark's `--smart`
- Clean AST representation
- HTML rendering, safe by default
- CommonMark rendering (normalized markdown that parses back to the same document)

## Building

```bash
zig build
```

## Usage

### As a Library

Add zmark to your project's `build.zig.zon`:

```bash
zig fetch --save git+https://github.com/AussieGuy0/zmark
```

Then in your `build.zig`:

```zig
const zmark = b.dependency("zmark", .{});
exe.root_module.addImport("zmark", zmark.module("zmark"));
```

Use in your code:

```zig
const std = @import("std");
const zmark = @import("zmark");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var parser = try zmark.Parser.init(allocator);
    defer parser.deinit();

    const ast = try parser.parse("# Hello, World!");

    var renderer = try zmark.html.HtmlRenderer.init(allocator);
    defer renderer.deinit();
    const output = try renderer.render(ast);
    defer allocator.free(output);

    try std.Io.File.stdout().writeStreamingAll(init.io, output);
}
```

#### Smart punctuation

Off by default. When enabled, straight quotes become curly quotes (`'` with no
matching quote is an apostrophe), `--` becomes an en dash, `---` an em dash,
and `...` an ellipsis. Backslash-escaped characters are left alone.

```zig
var parser = try zmark.Parser.initWithOptions(allocator, .{ .smart = true });
```

#### Raw HTML and unsafe links

Like cmark, the renderer is safe by default: raw HTML is replaced with
`<!-- raw HTML omitted -->`, and links and images with `javascript:`,
`vbscript:`, `file:` or non-image `data:` URLs get an empty URL. This makes it
suitable for untrusted input. To render everything as written:

```zig
var renderer = try zmark.html.HtmlRenderer.initWithOptions(allocator, .{ .unsafe = true });
```

#### CommonMark output

`CommonMarkRenderer` writes the document back out as CommonMark, in a
normalized form: ATX headings, fenced code blocks, `*` emphasis and inline
links, with backslash escapes wherever text could be read as markup.

```zig
var renderer = zmark.commonmark.CommonMarkRenderer.init(allocator, .{});
defer renderer.deinit();
const markdown = try renderer.render(ast);
defer allocator.free(markdown);
```

### As a CLI tool

```bash
# Read from stdin, write to stdout
./zig-out/bin/zmark < input.md > output.html

# Pass raw HTML and unsafe links through as written
./zig-out/bin/zmark --unsafe < input.md > output.html

# Smart punctuation
./zig-out/bin/zmark --smart < input.md > output.html

# Normalized CommonMark instead of HTML
./zig-out/bin/zmark -t commonmark < input.md > output.md

# Or use zig build run
zig build run < input.md > output.html
```

### Running Tests

```bash
# Run all tests (including the CommonMark spec, cmark's regression and smart
# punctuation tests, and round trips through the CommonMark renderer)
zig build test
```

cmark's Python test scripts in `tests/` can also be run against the CLI:

```bash
zig build -Doptimize=ReleaseFast
cd tests
python3 spec_tests.py --spec spec.txt --program ../zig-out/bin/zmark
python3 spec_tests.py --spec regression.txt --program ../zig-out/bin/zmark
python3 spec_tests.py --spec smart_punct.txt --program "../zig-out/bin/zmark --smart"
python3 roundtrip_tests.py --spec spec.txt --program ../zig-out/bin/zmark
python3 entity_tests.py --program ../zig-out/bin/zmark
python3 pathological_tests.py --program ../zig-out/bin/zmark
```

## Project Structure

```
zmark/
├── src/
│   ├── main.zig           # CLI entry point
│   ├── parser.zig         # Main parser coordinator
│   ├── blocks.zig         # Block-level parsing
│   ├── inlines.zig        # Inline parsing
│   ├── node.zig           # AST node definitions
│   ├── scanner.zig        # Input scanning utilities
│   ├── html.zig           # HTML renderer
│   ├── commonmark.zig     # CommonMark renderer
│   ├── entities.zig       # HTML entity handling
│   ├── spec_tests.zig     # CommonMark spec test runner
│   └── utils.zig          # Utility functions
├── tests/
│   └── spec.txt           # CommonMark spec test cases
├── build.zig             # Build configuration
└── README.md             # This file
```

## License

MIT

## References

- [CommonMark Spec 0.31.2](https://spec.commonmark.org/0.31.2/)
- [cmark reference implementation](https://github.com/commonmark/cmark)
