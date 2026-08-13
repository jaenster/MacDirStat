//! A synthetic tree, built in memory, for screenshots and for trying the
//! interface without measuring anything real.
//!
//! Documentation images must never come from a real home folder. Writing a
//! convincing stand-in to disk is possible but slow and enormous — the point of
//! a disk-usage tool is folders in the hundreds of gigabytes. So the shape is
//! declared here instead and materialised straight into the node tree: no
//! syscalls, no waiting, and the same numbers every time.
//!
//! `tools/make-sample-tree.sh` still writes real files; that one exists to
//! check totals against `du`, which needs a filesystem to disagree with.

const std = @import("std");
const model = @import("model.zig");

const KiB = 1024;
const MiB = 1024 * KiB;
const GiB = 1024 * MiB;

const Item = union(enum) {
    /// A directory. `bundle` marks the packages that count as one item.
    dir: struct {
        name: []const u8,
        children: []const Item,
        bundle: bool = false,
    },
    /// One named file. `logical` defaults to `physical`; giving it separately
    /// is how sparse files are expressed.
    file: struct {
        name: []const u8,
        physical: u64,
        logical: ?u64 = null,
    },
    /// A run of similar files, which is what caches and dependency trees are.
    many: struct {
        prefix: []const u8,
        ext: []const u8,
        count: u32,
        each: u64,
    },
};

fn project(
    comptime name: []const u8,
    comptime source_ext: []const u8,
    comptime sources: u32,
    comptime artifacts: u32,
) Item {
    return .{ .dir = .{ .name = name, .children = &.{
        .{ .many = .{ .prefix = "mod", .ext = source_ext, .count = sources, .each = 14 * KiB } },
        .{ .dir = .{ .name = "tests", .children = &.{
            .{ .many = .{ .prefix = "test", .ext = source_ext, .count = sources / 3, .each = 9 * KiB } },
        } } },
        .{ .dir = .{ .name = "build", .children = &.{
            .{ .many = .{ .prefix = "obj", .ext = "o", .count = artifacts, .each = 180 * KiB } },
            .{ .file = .{ .name = "libcore.a", .physical = 42 * MiB } },
        } } },
        .{ .dir = .{ .name = ".git", .children = &.{
            .{ .many = .{ .prefix = "pack-", .ext = "pack", .count = 22, .each = 34 * MiB } },
        } } },
        .{ .file = .{ .name = "README.md", .physical = 12 * KiB } },
        .{ .file = .{ .name = "build.zig.zon", .physical = 3 * KiB } },
    } } };
}

/// The tree. Proportions are what a working machine actually looks like: a
/// Library nobody reads, a code directory with an absurd file count, and one
/// sparse disk image that dwarfs everything if you measure it the wrong way.
const home = [_]Item{
    .{ .dir = .{ .name = "Library", .children = &.{
        .{ .dir = .{ .name = "Caches", .children = &.{
            .{ .many = .{ .prefix = "chunk", .ext = "cache", .count = 900, .each = 2400 * KiB } },
            .{ .many = .{ .prefix = "bottle", .ext = "bottle", .count = 64, .each = 168 * MiB } },
            .{ .many = .{ .prefix = "shard", .ext = "bin", .count = 420, .each = 6 * MiB } },
        } } },
        .{ .dir = .{ .name = "Application Support", .children = &.{
            .{ .dir = .{ .name = "Code", .children = &.{
                .{ .many = .{ .prefix = "entry", .ext = "bin", .count = 1200, .each = 900 * KiB } },
            } } },
            .{ .dir = .{ .name = "Slack", .children = &.{
                .{ .many = .{ .prefix = "0000", .ext = "ldb", .count = 380, .each = 1400 * KiB } },
            } } },
            .{ .dir = .{ .name = "MobileSync", .children = &.{
                .{ .file = .{ .name = "device-backup.bak", .physical = 38 * GiB } },
            } } },
        } } },
        .{ .dir = .{ .name = "Developer", .children = &.{
            .{ .many = .{ .prefix = "Module", .ext = "o", .count = 2600, .each = 1200 * KiB } },
            .{ .many = .{ .prefix = "Index", .ext = "swiftmodule", .count = 340, .each = 4 * MiB } },
        } } },
        .{ .dir = .{ .name = "Containers", .children = &.{
            .{ .many = .{ .prefix = "group", .ext = "plist", .count = 620, .each = 38 * KiB } },
        } } },
    } } },

    .{ .dir = .{ .name = "code", .children = &.{
        project("engine", "zig", 260, 900),
        project("protocol", "zig", 140, 320),
        project("pathfinding", "zig", 90, 210),
        project("gateway", "go", 180, 260),
        project("telemetry", "go", 80, 120),
        project("imaging", "c", 120, 380),
        project("dashboard", "ts", 300, 140),
        project("designsystem", "ts", 160, 90),
        .{ .dir = .{ .name = "node_modules", .children = &.{
            .{ .many = .{ .prefix = "pkg", .ext = "js", .count = 2400, .each = 11 * KiB } },
            .{ .many = .{ .prefix = "pkg", .ext = "map", .count = 900, .each = 26 * KiB } },
            .{ .many = .{ .prefix = "pkg", .ext = "json", .count = 1100, .each = 2 * KiB } },
        } } },
    } } },

    .{ .dir = .{ .name = "Pictures", .children = &.{
        .{ .dir = .{ .name = "Photos Library.photoslibrary", .bundle = true, .children = &.{
            .{ .many = .{ .prefix = "IMG_", .ext = "heic", .count = 1400, .each = 3400 * KiB } },
            .{ .many = .{ .prefix = "IMG_", .ext = "mov", .count = 90, .each = 210 * MiB } },
            .{ .file = .{ .name = "Photos.sqlite", .physical = 1200 * MiB } },
        } } },
        .{ .many = .{ .prefix = "Screenshot ", .ext = "png", .count = 260, .each = 1800 * KiB } },
    } } },

    // The reason on-disk is the default: an enormous reservation, a fraction of
    // it actually occupied.
    .{ .dir = .{ .name = ".docker", .children = &.{
        .{ .file = .{ .name = "Docker.raw", .physical = 34 * GiB, .logical = 1024 * GiB } },
    } } },
    .{ .dir = .{ .name = "VMs", .children = &.{
        .{ .file = .{ .name = "ubuntu-dev.vmdk", .physical = 18 * GiB, .logical = 240 * GiB } },
        .{ .file = .{ .name = "windows-test.vmdk", .physical = 26 * GiB, .logical = 180 * GiB } },
    } } },

    .{ .dir = .{ .name = "Downloads", .children = &.{
        .{ .file = .{ .name = "Xcode_16.xip", .physical = 7400 * MiB } },
        .{ .file = .{ .name = "archive-2024.zip", .physical = 2800 * MiB } },
        .{ .file = .{ .name = "recording.mp4", .physical = 1900 * MiB } },
        .{ .many = .{ .prefix = "paper-", .ext = "pdf", .count = 48, .each = 2400 * KiB } },
    } } },

    .{ .dir = .{ .name = "Documents", .children = &.{
        .{ .many = .{ .prefix = "invoice-", .ext = "pdf", .count = 180, .each = 320 * KiB } },
        .{ .many = .{ .prefix = "note-", .ext = "md", .count = 420, .each = 14 * KiB } },
        .{ .file = .{ .name = "accounts.sqlite", .physical = 640 * MiB } },
    } } },

    .{ .dir = .{ .name = "Applications", .children = &.{
        .{ .dir = .{ .name = "Editor.app", .bundle = true, .children = &.{
            .{ .file = .{ .name = "Editor", .physical = 620 * MiB } },
            .{ .many = .{ .prefix = "asset", .ext = "nib", .count = 140, .each = 260 * KiB } },
        } } },
        .{ .dir = .{ .name = "Browser.app", .bundle = true, .children = &.{
            .{ .file = .{ .name = "Browser", .physical = 1400 * MiB } },
            .{ .many = .{ .prefix = "locale", .ext = "pak", .count = 90, .each = 3 * MiB } },
        } } },
    } } },

    .{ .dir = .{ .name = ".npm", .children = &.{
        .{ .many = .{ .prefix = "content-", .ext = "bin", .count = 2200, .each = 96 * KiB } },
    } } },
    .{ .dir = .{ .name = ".cargo", .children = &.{
        .{ .many = .{ .prefix = "crate-", .ext = "crate", .count = 760, .each = 280 * KiB } },
    } } },
    .{ .dir = .{ .name = "Desktop", .children = &.{
        .{ .many = .{ .prefix = "Screenshot ", .ext = "png", .count = 22, .each = 1400 * KiB } },
        .{ .file = .{ .name = "todo.md", .physical = 4 * KiB } },
    } } },
};

/// Name the root is given. Shows up as the top row, so it should read like a
/// home folder rather than like a test fixture.
pub const root_name = "jaenster";

pub fn build(tree: *model.Tree) !void {
    tree.root_path = try tree.allocator.dupe(u8, "/Users/" ++ root_name);

    const root = tree.nodes.allocRun(1) orelse return error.OutOfNodes;
    tree.root = root;
    const name = tree.internName(root_name);
    tree.nodes.at(root).* = std.mem.zeroes(model.Node);
    tree.nodes.at(root).parent = model.none;
    tree.nodes.at(root).kind = .dir;
    tree.nodes.at(root).name_off = name.off;
    tree.nodes.at(root).name_len = name.len;
    tree.nodes.at(root).dir_count = 1;

    try materialize(tree, root, &home, 0);
    tree.sortChildren(.{ .size = .physical }, false);
}

fn expandedCount(items: []const Item) u32 {
    var total: u32 = 0;
    for (items) |item| {
        total += switch (item) {
            .many => |m| m.count,
            else => 1,
        };
    }
    return total;
}

fn materialize(tree: *model.Tree, parent: u32, items: []const Item, depth: u16) !void {
    const count = expandedCount(items);
    if (count == 0) return;
    const run = tree.nodes.allocRun(count) orelse return error.OutOfNodes;
    tree.publishChildren(parent, run, count);

    var cursor = run;
    var name_buf: [128]u8 = undefined;

    for (items) |item| switch (item) {
        .dir => |d| {
            const index = cursor;
            cursor += 1;
            const name = tree.internName(d.name);
            tree.nodes.at(index).* = std.mem.zeroes(model.Node);
            tree.nodes.at(index).parent = parent;
            tree.nodes.at(index).kind = .dir;
            tree.nodes.at(index).flags = .{ .bundle = d.bundle };
            tree.nodes.at(index).name_off = name.off;
            tree.nodes.at(index).name_len = name.len;
            tree.nodes.at(index).depth = depth + 1;
            tree.nodes.at(index).dir_count = 1;
            tree.propagate(parent, .{ .dirs = 1 });
            try materialize(tree, index, d.children, depth + 1);
        },
        .file => |f| {
            const index = cursor;
            cursor += 1;
            addFile(tree, index, parent, depth + 1, f.name, f.physical, f.logical orelse f.physical, d_bundle(tree, parent));
        },
        .many => |m| {
            var i: u32 = 0;
            while (i < m.count) : (i += 1) {
                const index = cursor;
                cursor += 1;
                const written = std.fmt.bufPrint(&name_buf, "{s}{d:0>4}.{s}", .{ m.prefix, i, m.ext }) catch continue;
                addFile(tree, index, parent, depth + 1, written, m.each, m.each, d_bundle(tree, parent));
            }
        },
    };
}

/// Whether `index` sits inside a package, so extension totals do not count a
/// bundle's contents on top of the bundle itself.
fn d_bundle(tree: *model.Tree, index: u32) bool {
    const node = tree.nodes.at(index);
    return node.flags.bundle or node.flags.in_bundle;
}

fn addFile(
    tree: *model.Tree,
    index: u32,
    parent: u32,
    depth: u16,
    name: []const u8,
    physical: u64,
    logical: u64,
    in_bundle: bool,
) void {
    const interned = tree.internName(name);
    tree.nodes.at(index).* = std.mem.zeroes(model.Node);
    tree.nodes.at(index).parent = parent;
    tree.nodes.at(index).kind = .file;
    tree.nodes.at(index).flags = .{ .in_bundle = in_bundle };
    tree.nodes.at(index).name_off = interned.off;
    tree.nodes.at(index).name_len = interned.len;
    tree.nodes.at(index).depth = depth;
    tree.nodes.at(index).physical = physical;
    tree.nodes.at(index).logical = logical;
    tree.nodes.at(index).file_count = 1;
    tree.propagate(parent, .{ .logical = logical, .physical = physical, .files = 1 });
}

test "demo tree is consistent" {
    var tree = try model.Tree.init(std.testing.allocator);
    defer tree.deinit();
    try build(&tree);

    const root = tree.totalsOf(tree.root);
    try std.testing.expect(root.files > 10_000);
    try std.testing.expect(root.physical > 100 * GiB);
    // The sparse images make logical far larger, which is the whole point.
    try std.testing.expect(root.logical > root.physical * 2);

    // Every child's totals must sum to the root's, or propagation is wrong.
    var sum_physical: u64 = 0;
    var i: u32 = 0;
    while (i < tree.childCount(tree.root)) : (i += 1) {
        sum_physical += tree.totalsOf(tree.sortedChild(tree.root, i)).physical;
    }
    try std.testing.expectEqual(root.physical, sum_physical);
}
