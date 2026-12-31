//! core/key_index — where a key is in a `Map` that is being built, without a look at each entry.
//!
//! `Map.index_of` compares a key with every entry, which is the quickest way for the few keys that
//! most objects have. An object with 80,000 keys costs three thousand million comparisons that way.
//! This is a table of hashes beside the entries, for the time that a parser fills the map.
//!
//! The hash is Wyhash and not secret: keys that somebody has made to collide slow one parse down to
//! what it costs without the table, and change nothing else.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Map = @import("value.zig").Map;

/// A map for fewer entries needs no table.
pub const entries_min: u32 = 16;

pub const KeyIndex = struct {
    /// The number of an entry in the slot where its hash begins, or in one after it. Empty if the
    /// map is small.
    slots: []u32,

    const none: u32 = std.math.maxInt(u32);

    pub const empty: KeyIndex = .{ .slots = &.{} };

    /// For a map that gets `count` entries at most. At most 16 bytes for each of them.
    pub fn init(allocator: Allocator, count: u32) error{OutOfMemory}!KeyIndex {
        if (count < entries_min) return .empty;
        const doubled = @as(usize, count) * 2;
        const size = std.math.ceilPowerOfTwo(usize, doubled) catch return error.OutOfMemory;
        assert(size >= doubled);
        assert(size <= @as(usize, count) * 4);
        const slots = try allocator.alloc(u32, size);
        @memset(slots, none);
        return .{ .slots = slots };
    }

    /// The place of `key` among the entries of `map`, all of which have been given to `add`.
    pub fn find(index: *const KeyIndex, map: *const Map, key: []const u8) ?u32 {
        if (index.slots.len == 0) return map.index_of(key);
        assert(map.count < index.slots.len);
        var slot = index.start_of(key);
        for (0..index.slots.len) |_| {
            const place = index.slots[slot];
            if (place == none) return null;
            assert(place < map.count);
            if (std.mem.eql(u8, map.entries[place].key, key)) return place;
            slot = index.after(slot);
        }
        unreachable; // proof: at most half of the slots are taken, so a search meets an empty one.
    }

    /// Notes the last entry of `map`, whose key is in no other one.
    pub fn add(index: *KeyIndex, map: *const Map) void {
        assert(map.count > 0);
        if (index.slots.len == 0) return;
        assert(@as(usize, map.count) * 2 <= index.slots.len);
        var slot = index.start_of(map.entries[map.count - 1].key);
        for (0..index.slots.len) |_| {
            if (index.slots[slot] == none) {
                index.slots[slot] = map.count - 1;
                return;
            }
            slot = index.after(slot);
        }
        unreachable; // proof: at most half of the slots are taken.
    }

    fn start_of(index: *const KeyIndex, key: []const u8) usize {
        assert(std.math.isPowerOfTwo(index.slots.len));
        const hash = std.hash.Wyhash.hash(0, key);
        return @intCast(hash & (index.slots.len - 1));
    }

    fn after(index: *const KeyIndex, slot: usize) usize {
        assert(slot < index.slots.len);
        return (slot + 1) & (index.slots.len - 1);
    }
};

test "key_index: finds each key of a map of any size, and no other" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u32{ 0, 1, entries_min - 1, entries_min, 33, 1000 }) |count| {
        var map: Map = .init(try arena.allocator().alloc(Map.Entry, count));
        var index: KeyIndex = try .init(arena.allocator(), count);
        try std.testing.expectEqual(count < entries_min, index.slots.len == 0);
        for (0..count) |number| {
            const key = try std.fmt.allocPrint(arena.allocator(), "key {d}", .{number});
            try std.testing.expectEqual(null, index.find(&map, key));
            map.put(key, .null) catch unreachable; // proof: each key is new, and there is room.
            index.add(&map);
            try std.testing.expectEqual(@as(?u32, @intCast(number)), index.find(&map, key));
        }
        for (map.items(), 0..) |entry, place| {
            try std.testing.expectEqual(@as(?u32, @intCast(place)), index.find(&map, entry.key));
        }
        try std.testing.expectEqual(null, index.find(&map, "key"));
        try std.testing.expectEqual(null, index.find(&map, ""));
    }
}

test "key_index: no memory is an error" {
    const failing = std.testing.failing_allocator;
    try std.testing.expectError(error.OutOfMemory, KeyIndex.init(failing, entries_min));
    try std.testing.expectEqual(0, (try KeyIndex.init(failing, entries_min - 1)).slots.len);
}
