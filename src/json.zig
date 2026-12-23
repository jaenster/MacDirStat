//! The scan as JSON, for scripts.
//!
//! Sizes are plain byte counts. Entries come largest first, limited by depth
//! and by count per folder, since a whole home folder is millions of nodes and
//! nobody wants those in one document.

const std = @import("std");
const model = @import("model.zig");
const extensions = @import("extensions.zig");

const Stringify = std.json.Stringify;

/// `Stringify` asserts that nesting stays within 256 levels, and each folder
/// takes two: its object and its `children` array.
const max_depth = 120;

pub const Options = struct {
    /// Levels below the root to include. 0 is the root alone; capped at
    /// `max_depth`.
    depth: u32 = 2,
    /// Entries listed per folder, and extensions listed overall.
    top: u32 = 12,
    /// Stop at `.app` and other packages rather than listing their contents.
    bundles_opaque: bool = true,
    /// Folders the scan could not open.
    unreadable: u64 = 0,
};

pub fn write(
    w: *std.Io.Writer,
    tree: *const model.Tree,
    table: *const extensions.Table,
    opts: Options,
) std.Io.Writer.Error!void {
    const root = tree.get(tree.root);
    var js: Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };

    try js.beginObject();
    try js.objectField("path");
    try writeString(&js, tree.root_path);
    try js.objectField("logical");
    try js.write(root.logical);
    try js.objectField("physical");
    try js.write(root.physical);
    try js.objectField("files");
    try js.write(root.file_count);
    try js.objectField("dirs");
    try js.write(root.dir_count);
    try js.objectField("unreadable");
    try js.write(opts.unreadable);

    // Slot 0 is the catch-all for files without an extension; it has no totals.
    const ranked = table.entries[1..];
    try js.objectField("extensions");
    try js.beginArray();
    for (ranked[0..@min(ranked.len, opts.top)]) |*entry| {
        try js.beginObject();
        try js.objectField("name");
        try writeString(&js, entry.name());
        try js.objectField("physical");
        try js.write(entry.bytes);
        try js.objectField("files");
        try js.write(entry.count);
        try js.endObject();
    }
    try js.endArray();

    try js.objectField("tree");
    try writeNode(&js, tree, tree.root, 0, opts);
    try js.endObject();
    try w.writeByte('\n');
}

fn writeNode(
    js: *Stringify,
    tree: *const model.Tree,
    index: u32,
    depth: u32,
    opts: Options,
) std.Io.Writer.Error!void {
    const node = tree.get(index);
    try js.beginObject();
    try js.objectField("name");
    try writeString(js, tree.name(index));
    try js.objectField("kind");
    try js.write(@tagName(node.kind));
    try js.objectField("logical");
    try js.write(node.logical);
    try js.objectField("physical");
    try js.write(node.physical);

    // Only when set: they are rare, and `false` on every entry is noise.
    inline for (.{ "bundle", "unreadable", "mount_point", "hard_link_copy" }) |flag| {
        if (@field(node.flags, flag)) {
            try js.objectField(flag);
            try js.write(true);
        }
    }

    if (node.isDir()) {
        try js.objectField("files");
        try js.write(node.file_count);
        try js.objectField("dirs");
        try js.write(node.dir_count);
        // The real number of children, so a list cut short can be told apart
        // from a complete one.
        try js.objectField("items");
        try js.write(node.children_len);

        if (depth < @min(opts.depth, max_depth) and !node.isLeafForDisplay(opts.bundles_opaque)) {
            try js.objectField("children");
            try js.beginArray();
            const shown = @min(node.children_len, opts.top);
            var i: u32 = 0;
            while (i < shown) : (i += 1) {
                try writeNode(js, tree, tree.sortedChild(index, i), depth + 1, opts);
            }
            try js.endArray();
        }
    }
    try js.endObject();
}

/// Names are bytes, JSON strings are Unicode. APFS only stores valid UTF-8 but
/// other volumes need not, and `Stringify` writes an invalid string as an array
/// of numbers; replace the bad bytes instead so a name is always a string.
fn writeString(js: *Stringify, bytes: []const u8) std.Io.Writer.Error!void {
    if (std.unicode.utf8ValidateSlice(bytes)) return js.write(bytes);

    // Every invalid byte can grow into a three-byte U+FFFD.
    var buf: [std.fs.max_path_bytes * 3]u8 = undefined;
    const clipped = bytes[0..@min(bytes.len, std.fs.max_path_bytes)];
    const text = std.fmt.bufPrint(&buf, "{f}", .{std.unicode.fmtUtf8(clipped)}) catch unreachable;
    try js.write(text);
}

/// A folder with awkward names, a bundle, and one level more than the default
/// depth shows.
fn sampleTree() !model.Tree {
    var tree = try model.Tree.init(std.testing.allocator);
    errdefer tree.deinit();
    tree.root_path = try std.testing.allocator.dupe(u8, "/tmp/sample");
    tree.root = try addChildren(&tree, model.none, &.{.{ "sample", .dir, 0 }});
    const top = try addChildren(&tree, tree.root, &.{
        .{ "small.txt", .file, 10 },
        .{ "say \"hi\"\n.txt", .file, 20 },
        .{ "bad\xff.bin", .file, 30 },
        .{ "Thing.app", .dir, 0 },
        .{ "a", .dir, 0 },
    });
    tree.get(top + 3).flags.bundle = true;
    const inner = try addChildren(&tree, top + 3, &.{.{ "inner.bin", .file, 1000 }});
    tree.get(inner).flags.in_bundle = true;
    const b = try addChildren(&tree, top + 4, &.{.{ "b", .dir, 0 }});
    const c = try addChildren(&tree, b, &.{.{ "c", .dir, 0 }});
    _ = try addChildren(&tree, c, &.{.{ "deep.txt", .file, 500 }});
    tree.sortChildren(.{ .size = .physical }, false);
    return tree;
}

fn addChildren(
    tree: *model.Tree,
    parent: u32,
    children: []const struct { []const u8, model.Kind, u64 },
) !u32 {
    const run = tree.nodes.allocRun(children.len) orelse return error.OutOfNodes;
    var delta = model.Tree.Delta{};
    for (children, 0..) |entry, i| {
        const name, const kind, const size = entry;
        const interned = tree.internName(name);
        const is_dir = kind == .dir;
        tree.get(run + @as(u32, @intCast(i))).* = .{
            .logical = size,
            .physical = size,
            .children_off = 0,
            .children_len = 0,
            .parent = parent,
            .name_off = interned.off,
            .name_len = interned.len,
            .ext_id = 0,
            .kind = kind,
            .flags = .{},
            .depth = 0,
            .file_count = @intFromBool(!is_dir),
            .dir_count = @intFromBool(is_dir),
        };
        delta.logical += size;
        delta.physical += size;
        delta.files += @intFromBool(!is_dir);
        delta.dirs += @intFromBool(is_dir);
    }
    if (parent != model.none) {
        tree.publishChildren(parent, run, @intCast(children.len));
        tree.propagate(parent, delta);
    }
    return run;
}

/// Write the tree and read it back, so the tests check what a consumer sees.
fn roundTrip(tree: *model.Tree, opts: Options) !std.json.Parsed(std.json.Value) {
    const gpa = std.testing.allocator;
    var table = try extensions.build(gpa, tree, opts.bundles_opaque, .physical);
    defer table.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try write(&out.writer, tree, &table, opts);
    return std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{ .allocate = .alloc_always });
}

fn child(value: std.json.Value, i: usize) std.json.Value {
    return value.object.get("children").?.array.items[i];
}

test "json carries totals, and children largest first" {
    var tree = try sampleTree();
    defer tree.deinit();
    const parsed = try roundTrip(&tree, .{ .unreadable = 3 });
    defer parsed.deinit();

    const doc = parsed.value.object;
    try std.testing.expectEqualStrings("/tmp/sample", doc.get("path").?.string);
    try std.testing.expectEqual(1560, doc.get("physical").?.integer);
    try std.testing.expectEqual(5, doc.get("files").?.integer);
    try std.testing.expectEqual(3, doc.get("unreadable").?.integer);
    try std.testing.expectEqualStrings(".app", doc.get("extensions").?.array.items[0].object.get("name").?.string);

    const root = doc.get("tree").?;
    try std.testing.expectEqual(5, root.object.get("items").?.integer);
    try std.testing.expectEqualStrings("Thing.app", child(root, 0).object.get("name").?.string);
    try std.testing.expectEqualStrings("a", child(root, 1).object.get("name").?.string);
    try std.testing.expectEqualStrings("small.txt", child(root, 4).object.get("name").?.string);
}

test "json escapes names and replaces invalid UTF-8" {
    var tree = try sampleTree();
    defer tree.deinit();
    const parsed = try roundTrip(&tree, .{});
    defer parsed.deinit();

    const root = parsed.value.object.get("tree").?;
    try std.testing.expectEqualStrings("bad\u{FFFD}.bin", child(root, 2).object.get("name").?.string);
    try std.testing.expectEqualStrings("say \"hi\"\n.txt", child(root, 3).object.get("name").?.string);
}

test "json stops at the depth and count asked for" {
    var tree = try sampleTree();
    defer tree.deinit();

    const shallow = try roundTrip(&tree, .{ .depth = 1, .top = 2 });
    defer shallow.deinit();
    const root = shallow.value.object.get("tree").?;
    try std.testing.expectEqual(2, root.object.get("children").?.array.items.len);
    // Cut short, but the real count and size are still there.
    try std.testing.expectEqual(5, root.object.get("items").?.integer);
    try std.testing.expectEqual(null, child(root, 1).object.get("children"));
    try std.testing.expectEqual(500, child(root, 1).object.get("physical").?.integer);

    const deep = try roundTrip(&tree, .{ .depth = 4 });
    defer deep.deinit();
    const c = child(child(child(deep.value.object.get("tree").?, 1), 0), 0);
    try std.testing.expectEqualStrings("deep.txt", child(c, 0).object.get("name").?.string);
}

test "json keeps bundles closed unless asked to look inside" {
    var tree = try sampleTree();
    defer tree.deinit();

    const closed = try roundTrip(&tree, .{});
    defer closed.deinit();
    const app = child(closed.value.object.get("tree").?, 0).object;
    try std.testing.expect(app.get("bundle").?.bool);
    try std.testing.expectEqual(null, app.get("children"));

    const open = try roundTrip(&tree, .{ .bundles_opaque = false });
    defer open.deinit();
    const inside = child(child(open.value.object.get("tree").?, 0), 0);
    try std.testing.expectEqualStrings("inner.bin", inside.object.get("name").?.string);
}

test "json survives a tree deeper than the writer can nest" {
    var tree = try model.Tree.init(std.testing.allocator);
    defer tree.deinit();
    tree.root_path = try std.testing.allocator.dupe(u8, "/d");
    tree.root = try addChildren(&tree, model.none, &.{.{ "d", .dir, 0 }});
    var parent = tree.root;
    for (0..200) |_| parent = try addChildren(&tree, parent, &.{.{ "d", .dir, 0 }});
    tree.sortChildren(.{ .size = .physical }, false);

    const parsed = try roundTrip(&tree, .{ .depth = std.math.maxInt(u32) });
    defer parsed.deinit();
    try std.testing.expectEqual(201, parsed.value.object.get("dirs").?.integer);
}
