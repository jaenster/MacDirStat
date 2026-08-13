//! Per-extension totals and the colour assignment the treemap draws with.
//!
//! Built in one pass over the scanned nodes once the walk finishes. Colours go
//! to the largest extensions by total bytes; everything past the palette shares
//! a neutral grey, which is what makes the map readable rather than a confetti
//! of hues.

const std = @import("std");
const model = @import("model.zig");
const format = @import("format.zig");

pub const Rgba = extern struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn scaled(self: Rgba, factor: f64) Rgba {
        return .{
            .r = clamp8(@as(f64, @floatFromInt(self.r)) * factor),
            .g = clamp8(@as(f64, @floatFromInt(self.g)) * factor),
            .b = clamp8(@as(f64, @floatFromInt(self.b)) * factor),
            .a = self.a,
        };
    }
};

fn clamp8(v: f64) u8 {
    if (v <= 0) return 0;
    if (v >= 255) return 255;
    return @intFromFloat(v);
}

/// Distinct at a glance and still distinct for the common forms of colour
/// blindness; ordered so the largest extensions get the most separable hues.
pub const palette = [_]Rgba{
    .{ .r = 0x4F, .g = 0x9D, .b = 0xF7 }, // blue
    .{ .r = 0xE5, .g = 0x4B, .b = 0x4B }, // red
    .{ .r = 0x4F, .g = 0xC1, .b = 0x6E }, // green
    .{ .r = 0xF2, .g = 0xC1, .b = 0x3C }, // yellow
    .{ .r = 0xB6, .g = 0x6D, .b = 0xE8 }, // purple
    .{ .r = 0x3F, .g = 0xC8, .b = 0xD0 }, // cyan
    .{ .r = 0xF2, .g = 0x8C, .b = 0x3B }, // orange
    .{ .r = 0xE8, .g = 0x6D, .b = 0xB0 }, // pink
    .{ .r = 0x8D, .g = 0xC8, .b = 0x3F }, // lime
    .{ .r = 0x6E, .g = 0x7C, .b = 0xE8 }, // indigo
    .{ .r = 0xC1, .g = 0x8D, .b = 0x5A }, // tan
    .{ .r = 0x5A, .g = 0xB0, .b = 0x9E }, // teal
};

pub const other_color = Rgba{ .r = 0x9A, .g = 0x9A, .b = 0xA2 };
pub const directory_color = Rgba{ .r = 0x7A, .g = 0x82, .b = 0x8C };
/// Extension id reserved for files whose extension did not earn a palette slot.
pub const other_id: u16 = 0;

pub const max_name_len = 24;

/// Colour for a file before the extension ranking exists, chosen by hashing the
/// extension. Stable within a run, and replaced by the ranked colour once the
/// scan completes.
pub fn provisionalColor(name: []const u8) Rgba {
    var buf: [max_name_len]u8 = undefined;
    const ext = format.extensionOf(name, &buf);
    if (ext.len == 0) return other_color;
    const hash = std.hash.Wyhash.hash(0, ext);
    return palette[hash % palette.len];
}

pub const Entry = struct {
    name_buf: [max_name_len]u8 = undefined,
    name_len: u8 = 0,
    bytes: u64 = 0,
    count: u64 = 0,
    color: Rgba = other_color,

    pub fn name(self: *const Entry) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const Table = struct {
    entries: []Entry,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Table) void {
        self.allocator.free(self.entries);
        self.* = undefined;
    }

    pub fn colorFor(self: *const Table, ext_id: u16) Rgba {
        if (ext_id >= self.entries.len) return other_color;
        return self.entries[ext_id].color;
    }

    pub fn get(self: *const Table, ext_id: u16) ?*const Entry {
        if (ext_id >= self.entries.len) return null;
        return &self.entries[ext_id];
    }
};

/// Total the extensions, rank them, and stamp each file node with its id.
///
/// Runs two passes over the node array: one to accumulate into a hash map, one
/// to rewrite `ext_id` after ranking has permuted the table.
pub fn build(
    allocator: std.mem.Allocator,
    tree: *model.Tree,
    bundles_opaque: bool,
    metric: model.Metric,
) !Table {
    var map: std.StringHashMapUnmanaged(u32) = .empty;
    defer map.deinit(allocator);

    var list: std.ArrayList(Entry) = .empty;
    errdefer list.deinit(allocator);

    // Slot 0 is reserved so an unranked file can always fall back to it.
    try list.append(allocator, .{ .name_len = 0, .color = other_color });
    var name_arena = std.heap.ArenaAllocator.init(allocator);
    defer name_arena.deinit();

    const nodes = tree.nodes.items();
    var ext_buf: [max_name_len]u8 = undefined;

    for (nodes) |*node| {
        // When bundles are opaque a bundle counts once, at its full subtree
        // size, and its contents must not be totalled again on top of that.
        if (bundles_opaque) {
            if (node.flags.in_bundle) continue;
            if (node.kind != .file and !node.flags.bundle) continue;
        } else {
            if (node.kind != .file) continue;
        }
        const ext = format.extensionOf(tree.name(indexOf(tree, node)), &ext_buf);
        if (ext.len == 0) {
            node.ext_id = other_id;
            continue;
        }
        const gop = try map.getOrPut(allocator, ext);
        if (!gop.found_existing) {
            if (list.items.len > std.math.maxInt(u16)) {
                _ = map.remove(ext);
                node.ext_id = other_id;
                continue;
            }
            const owned = try name_arena.allocator().dupe(u8, ext);
            gop.key_ptr.* = owned;
            gop.value_ptr.* = @intCast(list.items.len);
            var entry = Entry{ .name_len = @intCast(ext.len) };
            @memcpy(entry.name_buf[0..ext.len], ext);
            try list.append(allocator, entry);
        }
        const id = gop.value_ptr.*;
        list.items[id].bytes += switch (metric) {
            .physical => node.physical,
            .logical => node.logical,
        };
        list.items[id].count += 1;
        node.ext_id = @intCast(id);
    }

    // Rank by bytes, keeping slot 0 pinned as the catch-all.
    const entries = try list.toOwnedSlice(allocator);
    errdefer allocator.free(entries);

    var permutation = try allocator.alloc(u16, entries.len);
    defer allocator.free(permutation);
    var order = try allocator.alloc(u16, entries.len);
    defer allocator.free(order);
    for (order, 0..) |*slot, i| slot.* = @intCast(i);

    std.sort.pdq(u16, order[1..], entries, byBytesDescending);

    const ranked = try allocator.alloc(Entry, entries.len);
    errdefer allocator.free(ranked);
    for (order, 0..) |old, new| {
        ranked[new] = entries[old];
        permutation[old] = @intCast(new);
        ranked[new].color = if (new == 0)
            other_color
        else if (new - 1 < palette.len)
            palette[new - 1]
        else
            other_color;
    }
    allocator.free(entries);

    for (nodes) |*node| {
        if (node.ext_id < permutation.len) node.ext_id = permutation[node.ext_id];
    }

    return .{ .entries = ranked, .allocator = allocator };
}

fn byBytesDescending(entries: []Entry, a: u16, b: u16) bool {
    if (entries[a].bytes != entries[b].bytes) return entries[a].bytes > entries[b].bytes;
    return std.mem.lessThan(u8, entries[a].name(), entries[b].name());
}

fn indexOf(tree: *const model.Tree, node: *const model.Node) u32 {
    const base = tree.nodes.base;
    return @intCast((@intFromPtr(node) - @intFromPtr(base)) / @sizeOf(model.Node));
}

test "extension table ranks by total bytes and assigns palette colours" {
    const scan = @import("scan.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // .bin is the biggest by total, .txt second, .md third.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.bin", .data = &[_]u8{0} ** 5000 });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = &[_]u8{0} ** 900 });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = &[_]u8{0} ** 900 });
    try tmp.dir.writeFile(io, .{ .sub_path = "d.md", .data = &[_]u8{0} ** 100 });
    try tmp.dir.writeFile(io, .{ .sub_path = "Makefile", .data = &[_]u8{0} ** 10 });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try scan.testTmpPath(&tmp, &root_buf);

    var tree = try model.Tree.init(std.testing.allocator);
    defer tree.deinit();
    var scanner = scan.Scanner.init(std.testing.allocator, &tree, .{ .threads = 1 });
    defer scanner.deinit();
    try scanner.start(root);
    scanner.finish();

    var table = try build(std.testing.allocator, &tree, true, .logical);
    defer table.deinit();

    try std.testing.expectEqualStrings(".bin", table.entries[1].name());
    try std.testing.expectEqualStrings(".txt", table.entries[2].name());
    try std.testing.expectEqualStrings(".md", table.entries[3].name());
    try std.testing.expectEqual(@as(u64, 1800), table.entries[2].bytes);
    try std.testing.expectEqual(@as(u64, 2), table.entries[2].count);
    try std.testing.expectEqual(palette[0], table.entries[1].color);
    try std.testing.expectEqual(palette[1], table.entries[2].color);

    // Every file node must point at the entry describing it.
    var found_makefile = false;
    var i: u32 = 0;
    while (i < tree.childCount(tree.root)) : (i += 1) {
        const child = tree.sortedChild(tree.root, i);
        const node = tree.get(child);
        const name = tree.name(child);
        if (std.mem.eql(u8, name, "Makefile")) {
            found_makefile = true;
            // No extension, so it lands in the shared catch-all slot.
            try std.testing.expectEqual(other_id, node.ext_id);
        } else if (std.mem.eql(u8, name, "a.bin")) {
            try std.testing.expectEqualStrings(".bin", table.entries[node.ext_id].name());
        }
    }
    try std.testing.expect(found_makefile);
}
