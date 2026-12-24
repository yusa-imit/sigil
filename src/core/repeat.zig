//! Test-only helper shared by the module tests: `repeat("ab", 3)` is the comptime-known string
//! "ababab". Zig 0.17 removed the array multiplication operator; `@splat` replaces it for one
//! repeated element, this replaces it for a pattern of any length. Allocation: none.

const std = @import("std");
const assert = std.debug.assert;

/// `pattern` written `count` times. Comptime only; the result is a pointer to a constant, so it
/// concatenates with string literals and coerces to `[]const u8`.
pub inline fn repeat(
    comptime pattern: []const u8,
    comptime count: usize,
) *const [pattern.len * count]u8 {
    comptime assert(pattern.len > 0);
    comptime assert(count > 0);
    const parts: [count][pattern.len]u8 = comptime @splat(pattern[0..pattern.len].*);
    return comptime &@as([pattern.len * count]u8, @bitCast(parts));
}

test "repeat: writes the pattern in order, count times" {
    try std.testing.expectEqualStrings("a", repeat("a", 1));
    try std.testing.expectEqualStrings("aaaa", repeat("a", 4));
    try std.testing.expectEqualStrings("\x81\xa1k\x81\xa1k\x81\xa1k", repeat("\x81\xa1k", 3));
    try std.testing.expectEqualStrings("[éé]", "[" ++ repeat("é", 2) ++ "]");
    try std.testing.expectEqual(@as(usize, 6000), repeat("abc", 2000).len);
}
