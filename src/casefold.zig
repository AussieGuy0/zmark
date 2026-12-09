//! Unicode case folding and link label normalization.

const std = @import("std");
const table = @import("casefold_table.zig");

/// The full case folding of a code point as UTF-8, or null if it folds to
/// itself.
pub fn fold(cp: u21) ?[]const u8 {
    if (cp < 0x80) return null; // ASCII is handled by the caller
    const entries = &table.entries;
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (entries[mid].cp < cp) {
            lo = mid + 1;
        } else if (entries[mid].cp > cp) {
            hi = mid;
        } else {
            return entries[mid].fold;
        }
    }
    return null;
}

/// Normalizes a link label for matching, per the CommonMark spec: Unicode
/// case fold, strip leading and trailing whitespace, and collapse internal
/// whitespace runs to one space. Backslash escapes are left as they are.
/// Invalid UTF-8 is copied through unchanged. Caller owns the result.
pub fn normalizeLabel(allocator: std.mem.Allocator, label: []const u8) ![]u8 {
    var result = try std.ArrayList(u8).initCapacity(allocator, label.len);
    errdefer result.deinit(allocator);

    var pending_space = false;
    var i: usize = 0;
    while (i < label.len) {
        const ch = label[i];
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
            pending_space = result.items.len > 0; // drops leading whitespace
            i += 1;
            continue;
        }
        if (pending_space) {
            try result.append(allocator, ' ');
            pending_space = false;
        }

        if (ch < 0x80) {
            try result.append(allocator, std.ascii.toLower(ch));
            i += 1;
            continue;
        }

        const len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        const cp: ?u21 = if (i + len <= label.len)
            std.unicode.utf8Decode(label[i .. i + len]) catch null
        else
            null;
        if (cp == null) {
            try result.append(allocator, ch);
            i += 1;
            continue;
        }
        try result.appendSlice(allocator, fold(cp.?) orelse label[i .. i + len]);
        i += len;
    }

    return result.toOwnedSlice(allocator);
}

fn expectNormalized(expected: []const u8, label: []const u8) !void {
    const got = try normalizeLabel(std.testing.allocator, label);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(expected, got);
}

test "normalizeLabel" {
    try expectNormalized("foo bar", "  Foo \t\n BAR  ");
    try expectNormalized("ss", "ẞ");
    try expectNormalized("ss", "ß");
    try expectNormalized("strasse", "Straße");
    try expectNormalized("strasse", "STRAẞE");
    try expectNormalized("αβγ", "ΑΒΓ");
    try expectNormalized("\\[x\\]", "\\[X\\]");
    try expectNormalized("", "   ");
}

test "case folding matches across scripts" {
    // From cmark's regression tests: each pair must fold to the same string
    const a = try normalizeLabel(std.testing.allocator, "µÓĐĹŠƆƦǏǶȜɆΓΨϪЇЛЯҎҶӞԆԮՄႠႴᏸᲕᲩᲿḦṎṶẚỂỪἙἿὭᾑᾥᾼῢΩↃⓉⰍⰡⱩⲔⲼⳫꙢꜢꝌꝽꞪꟇꭾꮒꮦꮺＣＷ𐐐𐐤𐓀𐕰𐖅𐲅𐲙𐲭𑢮𖹂𖹖𞤊𞤞");
    defer std.testing.allocator.free(a);
    const b = try normalizeLabel(std.testing.allocator, "μóđĺšɔʀǐƕȝɇγψϫїляҏҷӟԇԯմⴀⴔᏰვჩჿḧṏṷaʾểừἑἷὥἡιὥιαιῢωↄⓣⰽⱑⱪⲕⲽⳬꙣꜣꝍᵹɦꟈᎮᏂᏖᏪｃｗ𐐸𐑌𐓨𐖗𐖬𐳅𐳙𐳭𑣎𖹢𖹶𞤬𞥀");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings(a, b);
}
