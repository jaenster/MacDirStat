//! Generates the application icon.
//!
//! The icon is a treemap, drawn by the same renderer the window uses, over a
//! small synthetic tree with hand-picked sizes and colours. Reusing the real
//! renderer means the icon cannot drift from what the app actually draws.
//!
//! Run `macdirstat --make-icon <dir>` to emit an `.iconset`, then
//! `iconutil -c icns <dir>`.

const std = @import("std");
const model = @import("model.zig");
const extensions = @import("extensions.zig");
const treemap = @import("treemap.zig");
const png = @import("png.zig");

const Rgba = extensions.Rgba;

/// Sizes Apple expects in an `.iconset`, as (pixels, file name).
const variants = [_]struct { px: u32, name: []const u8 }{
    .{ .px = 16, .name = "icon_16x16.png" },
    .{ .px = 32, .name = "icon_16x16@2x.png" },
    .{ .px = 32, .name = "icon_32x32.png" },
    .{ .px = 64, .name = "icon_32x32@2x.png" },
    .{ .px = 128, .name = "icon_128x128.png" },
    .{ .px = 256, .name = "icon_128x128@2x.png" },
    .{ .px = 256, .name = "icon_256x256.png" },
    .{ .px = 512, .name = "icon_256x256@2x.png" },
    .{ .px = 512, .name = "icon_512x512.png" },
    .{ .px = 1024, .name = "icon_512x512@2x.png" },
};

/// A composition that stays legible when shrunk to 16 px: a few large blocks
/// rather than the fine detail a real scan produces.
const blocks = [_]struct { size: u64, color: Rgba }{
    .{ .size = 34, .color = .{ .r = 0x4F, .g = 0x9D, .b = 0xF7 } }, // blue
    .{ .size = 22, .color = .{ .r = 0xE5, .g = 0x4B, .b = 0x4B } }, // red
    .{ .size = 16, .color = .{ .r = 0x4F, .g = 0xC1, .b = 0x6E } }, // green
    .{ .size = 11, .color = .{ .r = 0xF2, .g = 0xC1, .b = 0x3C } }, // yellow
    .{ .size = 8, .color = .{ .r = 0xB6, .g = 0x6D, .b = 0xE8 } }, // purple
    .{ .size = 5, .color = .{ .r = 0x3F, .g = 0xC8, .b = 0xD0 } }, // cyan
    .{ .size = 4, .color = .{ .r = 0xF2, .g = 0x8C, .b = 0x3B } }, // orange
};

pub fn writeIconset(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !void {
    var tree = try model.Tree.init(gpa);
    defer tree.deinit();

    const root = tree.nodes.allocRun(1) orelse return error.OutOfNodes;
    tree.root = root;
    tree.nodes.at(root).* = std.mem.zeroes(model.Node);
    tree.nodes.at(root).parent = model.none;
    tree.nodes.at(root).kind = .dir;

    const run = tree.nodes.allocRun(blocks.len) orelse return error.OutOfNodes;
    for (blocks, 0..) |block, i| {
        const index = run + @as(u32, @intCast(i));
        tree.nodes.at(index).* = std.mem.zeroes(model.Node);
        tree.nodes.at(index).parent = root;
        tree.nodes.at(index).kind = .file;
        tree.nodes.at(index).physical = block.size;
        tree.nodes.at(index).logical = block.size;
        // Entry 0 is the catch-all, so colours start at 1.
        tree.nodes.at(index).ext_id = @intCast(i + 1);
    }
    tree.publishChildren(root, run, blocks.len);
    tree.propagate(root, .{ .logical = totalSize(), .physical = totalSize(), .files = blocks.len });
    tree.sortChildren(.{ .size = .physical }, false);

    const entries = try gpa.alloc(extensions.Entry, blocks.len + 1);
    defer gpa.free(entries);
    entries[0] = .{ .color = extensions.other_color };
    for (blocks, 0..) |block, i| entries[i + 1] = .{ .color = block.color };
    const table = extensions.Table{ .entries = entries, .allocator = gpa };

    var out_dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
    defer out_dir.close(io);

    for (variants) |variant| {
        var canvas = try treemap.Canvas.init(gpa, variant.px, variant.px);
        defer canvas.deinit();

        var renderer = treemap.Renderer.init(gpa, &tree, &table, &canvas, .{
            // Fewer, rounder cushions than the window uses: at icon scale the
            // default shading reads as noise.
            .cushion_height = 0.62,
            .ambient = 0.30,
            .brightness = 1.25,
            .min_side = 2,
        });
        defer renderer.deinit();
        try renderer.render(tree.root);

        const bytes = try png.encode(gpa, canvas.pixels, variant.px, variant.px);
        defer gpa.free(bytes);
        try out_dir.writeFile(io, .{ .sub_path = variant.name, .data = bytes });
    }
}

fn totalSize() u64 {
    var sum: u64 = 0;
    for (blocks) |block| sum += block.size;
    return sum;
}

test "icon composition is ordered largest first" {
    var previous: u64 = std.math.maxInt(u64);
    for (blocks) |block| {
        try std.testing.expect(block.size <= previous);
        previous = block.size;
    }
    try std.testing.expect(totalSize() > 0);
}
