//! HTML entity and numeric character reference decoding.

const std = @import("std");
const table = @import("entities_table.zig");

/// A decoded character reference.
pub const Decoded = struct {
    /// Length of the reference in the source, from `&` to `;` inclusive
    len: usize,
    /// Replacement text for a named reference
    named: ?[]const u8 = null,
    /// Replacement text for a numeric reference, as UTF-8
    buf: [4]u8 = undefined,
    buf_len: u3 = 0,

    /// The replacement text. Only valid while this value is.
    pub fn str(self: *const Decoded) []const u8 {
        return self.named orelse self.buf[0..self.buf_len];
    }
};

/// Decodes the character reference starting with the `&` at `pos`, if any:
/// an HTML5 named reference like `&amp;`, or a numeric one like `&#35;`
/// or `&#x23;`.
pub fn decodeEntity(text: []const u8, pos: usize) ?Decoded {
    if (pos + 1 >= text.len or text[pos] != '&') return null;
    if (text[pos + 1] == '#') return decodeNumeric(text, pos);
    return decodeNamed(text, pos);
}

fn decodeNumeric(text: []const u8, pos: usize) ?Decoded {
    var i = pos + 2;
    const is_hex = i < text.len and (text[i] == 'x' or text[i] == 'X');
    if (is_hex) i += 1;

    // 1-7 decimal or 1-6 hexadecimal digits
    const max_digits: usize = if (is_hex) 6 else 7;
    const start = i;
    var value: u32 = 0;
    while (i < text.len and i - start < max_digits) : (i += 1) {
        const digit = std.fmt.charToDigit(text[i], if (is_hex) 16 else 10) catch break;
        value = value * (if (is_hex) @as(u32, 16) else 10) + digit;
    }
    if (i == start or i >= text.len or text[i] != ';') return null;

    // NUL, surrogates and values beyond Unicode become U+FFFD
    const cp: u21 = if (value == 0 or value > 0x10FFFF or (value >= 0xD800 and value <= 0xDFFF))
        0xFFFD
    else
        @intCast(value);

    var result = Decoded{ .len = i + 1 - pos };
    result.buf_len = @intCast(std.unicode.utf8Encode(cp, &result.buf) catch unreachable);
    return result;
}

fn decodeNamed(text: []const u8, pos: usize) ?Decoded {
    const start = pos + 1;
    // Names are ASCII alphanumerics; the longest is 31 characters
    var i = start;
    while (i < text.len and i - start <= 32 and std.ascii.isAlphanumeric(text[i])) : (i += 1) {}
    if (i == start or i >= text.len or text[i] != ';') return null;

    const value = lookupNamed(text[start..i]) orelse return null;
    return .{ .len = i + 1 - pos, .named = value };
}

/// The replacement text for an HTML5 entity name (without `&` and `;`).
pub fn lookupNamed(name: []const u8) ?[]const u8 {
    const entries = &table.entities;
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, entries[mid].name, name)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return entries[mid].value,
        }
    }
    return null;
}

fn expectDecoded(input: []const u8, expected: ?[]const u8) !void {
    const got = decodeEntity(input, 0);
    if (expected) |e| {
        try std.testing.expect(got != null);
        try std.testing.expectEqualStrings(e, got.?.str());
        try std.testing.expectEqual(input.len, got.?.len);
    } else {
        try std.testing.expect(got == null);
    }
}

test "named references" {
    try expectDecoded("&amp;", "&");
    try expectDecoded("&nbsp;", "\u{A0}");
    try expectDecoded("&CounterClockwiseContourIntegral;", "∳");
    try expectDecoded("&ngE;", "≧̸");
    try expectDecoded("&amp", null);
    try expectDecoded("&nosuchentity;", null);
    try expectDecoded("&;", null);
}

test "numeric references" {
    try expectDecoded("&#35;", "#");
    try expectDecoded("&#x22;", "\"");
    try expectDecoded("&#XD06;", "ആ");
    try expectDecoded("&#0;", "\u{FFFD}");
    try expectDecoded("&#xD800;", "\u{FFFD}");
    try expectDecoded("&#1114112;", "\u{FFFD}"); // 7 digits, beyond Unicode
    try expectDecoded("&#87654321;", null); // more than 7 digits
    try expectDecoded("&#x1234567;", null); // more than 6 hex digits
    try expectDecoded("&#;", null);
    try expectDecoded("&#x;", null);
    try expectDecoded("&#35", null);
}
