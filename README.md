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

#### kramdown compatibility

Two options make the block structure closer to
[kramdown](https://kramdown.gettalong.org/)'s, for renderers that want its
output (as [hyde](https://github.com/AussieGuy0/hyde) does):

- `keep_spaces`: the spaces at the start and end of a paragraph's lines are
  kept in its text, instead of dropped. Only the two spaces of a hard line
  break go.
- `html_to_close_tag`: an HTML block that starts with an element runs to that
  element's closing tag, across blank lines, and a line starting with a
  span-level element (`<img>`, `<a>`, `<span>`, ...) starts a paragraph.

```zig
var parser = try zmark.Parser.initWithOptions(allocator, .{ .keep_spaces = true, .html_to_close_tag = true });
```

Both are off by default, and the CommonMark spec tests run without them.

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

## Performance

zmark is faster than [cmark](https://github.com/commonmark/cmark), the C
reference implementation, and uses less memory. Measured with
`python3 tools/bench.py`: zmark built with Zig 0.17.1 (`-Doptimize=ReleaseFast`)
against cmark 0.30.2 (Ubuntu package), on a 4-core 2.3 GHz Xeon VM. Times are
wall clock, memory is peak resident size.

| Input | Output | cmark | zmark |
|---|---|---|---|
| spec.txt x200 (41 MB) | HTML | 587 ms, 288 MB | **382 ms, 201 MB** |
| spec.txt x200 (41 MB) | CommonMark | 921 ms, 277 MB | **433 ms, 201 MB** |
| synthetic doc x40 (43 MB) | HTML | 958 ms, 446 MB | **584 ms, 413 MB** |
| synthetic doc x40 (43 MB) | CommonMark | 1341 ms, 438 MB | **702 ms, 413 MB** |

Small and pathological inputs (HTML output, mean of 20 runs):

| Input | cmark | zmark |
|---|---|---|
| nested block quotes (50k) | 8.5 ms | **7.1 ms** |
| nested lists (1k deep) | 10.6 ms | **7.7 ms** |
| unclosed emphasis (300k) | 47.7 ms | **34.7 ms** |
| nested brackets (100k) | 15.6 ms | **4.2 ms** |
| unclosed links (200k) | 25.8 ms | **5.5 ms** |
| backticks (2 MB) | 9.4 ms | **5.9 ms** |
| nested emphasis (20k) | 1.4 ms | **0.6 ms** |
| many references (50k) | 18.2 ms | **13.7 ms** |

The synthetic document is generated by the script: paragraphs with emphasis,
code spans and links, plus headings, lists, code blocks and block quotes.
Results vary with hardware; run the script to compare on yours (it needs
`cmark` installed).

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
├── tools/
│   ├── bench.py           # Speed and memory comparison with cmark
│   ├── gen_casefold.py    # Generates src/casefold_table.zig
│   └── gen_entities.py    # Generates src/entities_table.zig
├── build.zig             # Build configuration
└── README.md             # This file
```

## License

MIT

## References

- [CommonMark Spec 0.31.2](https://spec.commonmark.org/0.31.2/)
- [cmark reference implementation](https://github.com/commonmark/cmark)
