const std = @import("std");

const usage =
    \\MacDirStat — disk usage as a treemap.
    \\
    \\  macdirstat [folder]              open the window, optionally scanning a folder
    \\  macdirstat --scan <folder>       scan headlessly and print totals
    \\    --tree                         also print the largest entries
    \\    --json                         print the scan as JSON instead
    \\    --depth N --top N              levels, and entries per folder, in the JSON
    \\    --render <out.png>             write the treemap to a PNG
    \\    --width N --height N           size of that PNG
    \\    --inside-bundles               descend into .app and other packages
    \\    --exclude <name>             skip entries with this name (screenshots)
    \\  macdirstat --demo                open the window on built-in sample data
    \\  macdirstat --snapshot <out.png>  capture the window, then quit
    \\    --snapshot-delay <seconds>   capture at a fixed delay instead of after the scan
    \\
;
const objc = @import("objc.zig");
const model = @import("model.zig");
const scan = @import("scan.zig");
const format = @import("format.zig");
const clock = @import("clock.zig");

const MachTaskBasicInfo = extern struct {
    virtual_size: u64,
    resident_size: u64,
    resident_size_max: u64,
    user_time: [2]i32,
    system_time: [2]i32,
    policy: i32,
    suspend_count: i32,
};
extern "c" fn mach_task_self() u32;
extern "c" fn task_info(task: u32, flavor: u32, info: *anyopaque, count: *u32) c_int;

fn rss() u64 {
    var info: MachTaskBasicInfo = undefined;
    var count: u32 = @sizeOf(MachTaskBasicInfo) / @sizeOf(u32);
    if (task_info(mach_task_self(), 20, &info, &count) != 0) return 0;
    return info.resident_size;
}
const extensions = @import("extensions.zig");
const json = @import("json.zig");
const treemap = @import("treemap.zig");
const png = @import("png.zig");
const ui = @import("ui.zig");
const icon = @import("icon.zig");

const Id = objc.Id;
const msg = objc.msgSend;

const style_titled: objc.NSUInteger = 1 << 0;
const style_closable: objc.NSUInteger = 1 << 1;
const style_miniaturizable: objc.NSUInteger = 1 << 2;
const style_resizable: objc.NSUInteger = 1 << 3;
const backing_buffered: objc.NSUInteger = 2;
const activation_policy_regular: objc.NSInteger = 0;

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();

    var scan_path: ?[]const u8 = null;
    var render_path: ?[]const u8 = null;
    var want_tree = false;
    var want_json = false;
    var json_opts: json.Options = .{};
    var inside_bundles = false;
    var snapshot_path: ?[]const u8 = null;
    var snapshot_delay: f64 = 0;
    var iconset_path: ?[]const u8 = null;
    var use_demo = false;
    var exclude: std.ArrayList([]const u8) = .empty;
    defer exclude.deinit(init.gpa);
    var gui_path: ?[]const u8 = null;
    var width: u32 = 1180;
    var height: u32 = 420;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--scan")) {
            scan_path = args.next() orelse return error.MissingPath;
        } else if (std.mem.eql(u8, arg, "--tree")) {
            want_tree = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            want_json = true;
        } else if (std.mem.eql(u8, arg, "--depth")) {
            json_opts.depth = try std.fmt.parseInt(u32, args.next() orelse return error.MissingValue, 10);
        } else if (std.mem.eql(u8, arg, "--top")) {
            json_opts.top = try std.fmt.parseInt(u32, args.next() orelse return error.MissingValue, 10);
        } else if (std.mem.eql(u8, arg, "--render")) {
            render_path = args.next() orelse return error.MissingPath;
        } else if (std.mem.eql(u8, arg, "--width")) {
            width = try std.fmt.parseInt(u32, args.next() orelse return error.MissingValue, 10);
        } else if (std.mem.eql(u8, arg, "--snapshot")) {
            snapshot_path = args.next() orelse return error.MissingPath;
        } else if (std.mem.eql(u8, arg, "--exclude")) {
            try exclude.append(init.gpa, args.next() orelse return error.MissingValue);
        } else if (std.mem.eql(u8, arg, "--demo")) {
            use_demo = true;
        } else if (std.mem.eql(u8, arg, "--make-icon")) {
            iconset_path = args.next() orelse return error.MissingPath;
        } else if (std.mem.eql(u8, arg, "--snapshot-delay")) {
            snapshot_delay = try std.fmt.parseFloat(f64, args.next() orelse return error.MissingValue);
        } else if (std.mem.eql(u8, arg, "--gui")) {
            gui_path = args.next() orelse return error.MissingPath;
        } else if (std.mem.eql(u8, arg, "--inside-bundles")) {
            inside_bundles = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            gui_path = arg;
        } else if (std.mem.eql(u8, arg, "--height")) {
            height = try std.fmt.parseInt(u32, args.next() orelse return error.MissingValue, 10);
        }
    }

    if (iconset_path) |path| return icon.writeIconset(init.gpa, init.io, path);

    if (scan_path) |path| {
        return runCli(init.gpa, init.io, path, want_tree, if (want_json) json_opts else null, render_path, width, height, !inside_bundles, exclude.items);
    }
    try ui.run(init.gpa, gui_path, snapshot_path, snapshot_delay, use_demo, exclude.items);
}

/// Headless scan, for checking totals against `du` and `find`.
fn runCli(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    want_tree: bool,
    json_opts: ?json.Options,
    render_path: ?[]const u8,
    width: u32,
    height: u32,
    bundles_opaque: bool,
    exclude: []const []const u8,
) !void {
    var tree = try model.Tree.init(gpa);
    defer tree.deinit();

    var scanner = scan.Scanner.init(gpa, &tree, .{ .exclude = exclude });
    defer scanner.deinit();

    const rss_start = rss();
    const timer = clock.Timer.start();
    try scanner.start(path);
    scanner.finish();
    const elapsed_ns = timer.read();
    const rss_scanned = rss();

    const root = tree.get(tree.root);
    var out_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    // With --json the document has stdout to itself, so the report goes nowhere.
    var discard_buf: [256]u8 = undefined;
    var discard: std.Io.Writer.Discarding = .init(&discard_buf);
    const w = if (json_opts == null) &stdout.interface else &discard.writer;

    var logical: [32]u8 = undefined;
    var physical: [32]u8 = undefined;
    try w.print("path      {s}\n", .{tree.root_path});
    try w.print("logical   {s} ({d} bytes)\n", .{ format.bytes(root.logical, &logical), root.logical });
    try w.print("physical  {s} ({d} bytes)\n", .{ format.bytes(root.physical, &physical), root.physical });
    try w.print("files     {d}\n", .{root.file_count});
    try w.print("dirs      {d}\n", .{root.dir_count});
    const node_bytes = tree.nodes.count() * @sizeOf(model.Node);
    const name_bytes = tree.names.count();
    const order_bytes = tree.order.count() * @sizeOf(u32);
    var nb: [32]u8 = undefined;
    var mb: [32]u8 = undefined;
    var ob: [32]u8 = undefined;
    var tb: [32]u8 = undefined;
    try w.print("nodes     {d} ({s} at {d} bytes each)\n", .{
        tree.nodes.count(), format.bytes(node_bytes, &nb), @sizeOf(model.Node),
    });
    try w.print("names     {s} ({d:.1} bytes average)\n", .{
        format.bytes(name_bytes, &mb),
        if (tree.nodes.count() == 0) @as(f64, 0) else @as(f64, @floatFromInt(name_bytes)) /
            @as(f64, @floatFromInt(tree.nodes.count())),
    });
    try w.print("order     {s}\n", .{format.bytes(order_bytes, &ob)});
    try w.print("total     {s}\n", .{format.bytes(node_bytes + name_bytes + order_bytes, &tb)});
    try w.print("skipped   {d} unreadable\n", .{scanner.progress.unreadable.load(.acquire)});
    try w.print("elapsed   {d:.2} ms\n", .{@as(f64, @floatFromInt(elapsed_ns)) / 1e6});
    if (elapsed_ns > 0) {
        const per_sec = @as(f64, @floatFromInt(root.file_count)) / (@as(f64, @floatFromInt(elapsed_ns)) / 1e9);
        try w.print("rate      {d:.0} files/s\n", .{per_sec});
    }

    var table = try extensions.build(gpa, &tree, bundles_opaque, .physical);
    defer table.deinit();
    const rss_table = rss();
    {
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        var c: [32]u8 = undefined;
        try w.print("rss       start {s} -> after scan {s} -> after extensions {s}\n", .{
            format.bytes(rss_start, &a),
            format.bytes(rss_scanned, &b),
            format.bytes(rss_table, &c),
        });
        try w.print("overhead  {s} beyond the tree's {s}\n", .{
            format.bytes(rss_table -| (tree.nodes.count() * @sizeOf(model.Node) + tree.names.count() + tree.order.count() * 4), &a),
            format.bytes(tree.nodes.count() * @sizeOf(model.Node) + tree.names.count() + tree.order.count() * 4, &b),
        });
    }

    try w.writeAll("\ntop extensions\n");
    var shown: usize = 0;
    for (table.entries[1..]) |entry| {
        if (shown == 12) break;
        var size_buf: [32]u8 = undefined;
        var pct_buf: [16]u8 = undefined;
        try w.print("  {s:<10} {s:>10}  {s:>6}  {d} files\n", .{
            entry.name(),
            format.bytes(entry.bytes, &size_buf),
            format.percent(entry.bytes, root.physical, &pct_buf),
            entry.count,
        });
        shown += 1;
    }

    if (render_path) |out_path| {
        var canvas = try treemap.Canvas.init(gpa, width, height);
        defer canvas.deinit();
        var renderer = treemap.Renderer.init(gpa, &tree, &table, &canvas, .{ .bundles_opaque = bundles_opaque });
        defer renderer.deinit();

        const draw_timer = clock.Timer.start();
        try renderer.render(tree.root);
        const draw_ms = draw_timer.millis();

        const bytes = try png.encode(gpa, canvas.pixels, width, height);
        defer gpa.free(bytes);
        var file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);

        try w.print("\nrendered  {s} ({d}x{d}, {d} cells, {d:.1} ms)\n", .{
            out_path, width, height, renderer.cells.items.len, draw_ms,
        });
    }

    if (want_tree) {
        try w.writeAll("\n");
        try printTree(&tree, tree.root, 0, w);
    }
    if (json_opts) |opts| {
        var full = opts;
        full.bundles_opaque = bundles_opaque;
        full.unreadable = scanner.progress.unreadable.load(.acquire);
        try json.write(&stdout.interface, &tree, &table, full);
    }
    try stdout.interface.flush();
}

fn printTree(tree: *const model.Tree, index: u32, depth: u32, w: *std.Io.Writer) !void {
    if (depth > 2) return;
    const node = tree.get(index);
    var size_buf: [32]u8 = undefined;
    try w.splatByteAll(' ', depth * 2);
    try w.print("{s:>10}  {s}{s}\n", .{
        format.bytes(node.physical, &size_buf),
        tree.name(index),
        if (node.isDir()) "/" else "",
    });
    const shown = @min(node.children_len, 12);
    var i: u32 = 0;
    while (i < shown) : (i += 1) {
        try printTree(tree, tree.sortedChild(index, i), depth + 1, w);
    }
}

