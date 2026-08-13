//! Squarified treemap with cushion shading.
//!
//! Layout follows Bruls, Huizing & van Wijk: children are packed in rows chosen
//! to keep rectangles near-square, which is what makes areas comparable by eye.
//! Shading follows van Wijk & van de Wetering: each level adds a parabolic
//! ridge to a shared surface, and the leaf shades that accumulated surface with
//! a directional light. The nesting you see in the picture is entirely that
//! surface — the rectangles themselves have no borders.

const std = @import("std");
const model = @import("model.zig");
const extensions = @import("extensions.zig");

const Tree = model.Tree;
const Rgba = extensions.Rgba;

pub const Metric = model.Metric;

pub const Options = struct {
    metric: Metric = .physical,
    /// Ridge height at the top level. Higher is glossier and more domed.
    cushion_height: f64 = 0.5,
    /// Ridge height multiplier per level of nesting.
    cushion_falloff: f64 = 0.78,
    /// Fraction of a surface's colour visible where no light reaches.
    ambient: f64 = 0.28,
    /// Overall gain applied after shading. Cushions spend most of their range
    /// below full brightness, so without this the map reads as muddy.
    brightness: f64 = 1.35,
    /// Light direction before normalisation; negative x/y puts it top-left.
    light: [3]f64 = .{ -2.0, -2.0, 10.0 },
    /// Stop descending once a rectangle is smaller than this, in pixels.
    min_side: f64 = 3.0,
    /// Draw a `.app` (and friends) as one cell instead of descending into it.
    bundles_opaque: bool = true,
    /// Skip cushion shading entirely; flat fills.
    flat: bool = false,
};

pub const Cell = struct {
    node: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn contains(self: Cell, px: i32, py: i32) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
};

const RectF = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    fn area(self: RectF) f64 {
        return self.w * self.h;
    }
};

/// `surface[0]` and `surface[1]` are the x² and y² coefficients, `surface[2]`
/// and `surface[3]` the x and y coefficients, of the accumulated cushion.
const Surface = [4]f64;

/// Recursion between `place`, `squarify` and `placeRow` rules out an inferred
/// error set; the only failure is growing the cell list.
pub const Error = std.mem.Allocator.Error;

pub const Canvas = struct {
    pixels: []Rgba,
    /// Node index per pixel, so hit testing is a lookup rather than a search.
    /// `model.none` marks background.
    hits: []u32,
    width: u32,
    height: u32,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !Canvas {
        const count = @as(usize, width) * @as(usize, height);
        const pixels = try allocator.alloc(Rgba, count);
        errdefer allocator.free(pixels);
        const hits = try allocator.alloc(u32, count);
        return .{
            .pixels = pixels,
            .hits = hits,
            .width = width,
            .height = height,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Canvas) void {
        self.allocator.free(self.pixels);
        self.allocator.free(self.hits);
        self.* = undefined;
    }

    pub fn resize(self: *Canvas, width: u32, height: u32) !void {
        if (self.width == width and self.height == height) return;
        const count = @as(usize, width) * @as(usize, height);
        self.pixels = try self.allocator.realloc(self.pixels, count);
        self.hits = try self.allocator.realloc(self.hits, count);
        self.width = width;
        self.height = height;
    }

    pub fn nodeAt(self: *const Canvas, x: i32, y: i32) ?u32 {
        if (x < 0 or y < 0) return null;
        const ux: u32 = @intCast(x);
        const uy: u32 = @intCast(y);
        if (ux >= self.width or uy >= self.height) return null;
        const hit = self.hits[uy * self.width + ux];
        return if (hit == model.none) null else hit;
    }

    pub fn clear(self: *Canvas, color: Rgba) void {
        @memset(self.pixels, color);
        @memset(self.hits, model.none);
    }
};

pub const Renderer = struct {
    tree: *const Tree,
    table: ?*const extensions.Table,
    canvas: *Canvas,
    opts: Options,
    cells: std.ArrayList(Cell),
    allocator: std.mem.Allocator,
    light: [3]f64,

    pub fn init(
        allocator: std.mem.Allocator,
        tree: *const Tree,
        table: ?*const extensions.Table,
        canvas: *Canvas,
        opts: Options,
    ) Renderer {
        const l = opts.light;
        const len = @sqrt(l[0] * l[0] + l[1] * l[1] + l[2] * l[2]);
        return .{
            .tree = tree,
            .table = table,
            .canvas = canvas,
            .opts = opts,
            .cells = .empty,
            .allocator = allocator,
            .light = .{ l[0] / len, l[1] / len, l[2] / len },
        };
    }

    pub fn deinit(self: *Renderer) void {
        self.cells.deinit(self.allocator);
    }

    /// Draw `root`'s subtree over the whole canvas.
    pub fn render(self: *Renderer, root: u32) Error!void {
        self.cells.clearRetainingCapacity();
        self.canvas.clear(.{ .r = 0x1A, .g = 0x1C, .b = 0x20 });
        if (root == model.none) return;
        if (self.sizeOf(root) == 0) return;

        const rect = RectF{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(self.canvas.width),
            .h = @floatFromInt(self.canvas.height),
        };
        // The root gets no ridge of its own: one dome spanning the whole canvas
        // would swamp the per-cell shading that carries the structure.
        try self.place(root, rect, .{ 0, 0, 0, 0 }, self.opts.cushion_height, true);
    }

    fn sizeOf(self: *const Renderer, index: u32) u64 {
        return self.tree.sizeFor(index, self.opts.metric);
    }

    fn place(
        self: *Renderer,
        index: u32,
        rect: RectF,
        surface: Surface,
        height: f64,
        is_root: bool,
    ) Error!void {
        if (rect.w < 1 or rect.h < 1) return;

        var next = surface;
        if (!self.opts.flat and !is_root) addRidge(rect, &next, height);

        const node = self.tree.get(index);
        const descend = !node.isLeafForDisplay(self.opts.bundles_opaque) and
            rect.w >= self.opts.min_side and rect.h >= self.opts.min_side;
        if (!descend) {
            try self.paint(index, rect, next);
            return;
        }
        try self.squarify(index, rect, next, height * self.opts.cushion_falloff);
    }

    /// Pack `parent`'s children into `rect`, one row at a time.
    ///
    /// Each row is grown while doing so improves the worst aspect ratio in it;
    /// the row is then laid along the rectangle's shorter side, which is the
    /// step that keeps cells from degenerating into slivers.
    fn squarify(self: *Renderer, parent: u32, rect: RectF, surface: Surface, height: f64) Error!void {
        const child_count = self.tree.childCount(parent);
        if (child_count == 0) return;

        // A scan in progress has no ranking yet, and squarification depends on
        // one: fed children in directory order it lays tiny ones first, which
        // produces sub-pixel bands that swallow everything behind them. Sort
        // what is about to be drawn. Only directories large enough to descend
        // into get here, so this stays cheap.
        var scratch: std.ArrayList(u32) = .empty;
        defer scratch.deinit(self.allocator);
        const order: []const u32 = self.tree.orderSlice(parent) orelse blk: {
            try scratch.ensureTotalCapacity(self.allocator, child_count);
            var i: u32 = 0;
            while (i < child_count) : (i += 1) {
                scratch.appendAssumeCapacity(self.tree.childIndex(parent, i));
            }
            std.sort.pdq(u32, scratch.items, Ranking{
                .tree = self.tree,
                .metric = self.opts.metric,
            }, Ranking.lessThan);
            break :blk scratch.items;
        };

        var total: f64 = 0;
        for (order) |child| total += @floatFromInt(self.sizeOf(child));
        if (total <= 0) return;

        // Children are largest first, which squarification wants.
        const scale = rect.area() / total;
        var remaining = rect;
        var start: usize = 0;

        while (start < order.len) {
            const first_area = @as(f64, @floatFromInt(self.sizeOf(order[start]))) * scale;
            // Sorted descending, so once areas vanish everything after is invisible.
            if (first_area <= 0) break;
            if (remaining.w < 1 or remaining.h < 1) break;

            const side = @min(remaining.w, remaining.h);
            var row_sum: f64 = 0;
            var row_min: f64 = std.math.inf(f64);
            var row_max: f64 = 0;
            var best = std.math.inf(f64);
            var end = start;

            while (end < order.len) {
                const a = @as(f64, @floatFromInt(self.sizeOf(order[end]))) * scale;
                if (a <= 0) break;
                const sum = row_sum + a;
                const lo = @min(row_min, a);
                const hi = @max(row_max, a);
                const ratio = worst(sum, lo, hi, side);
                if (end > start and ratio > best) break;
                row_sum = sum;
                row_min = lo;
                row_max = hi;
                best = ratio;
                end += 1;
            }

            remaining = try self.placeRow(order, start, end, row_sum, scale, remaining, surface, height);
            start = end;
        }
    }

    /// Lay children `[start, end)` across the short side of `rect` and return
    /// the space left over for the next row.
    fn placeRow(
        self: *Renderer,
        order: []const u32,
        start: usize,
        end: usize,
        row_sum: f64,
        scale: f64,
        rect: RectF,
        surface: Surface,
        height: f64,
    ) Error!RectF {
        // The row runs along the shorter side; `band` is its thickness.
        if (rect.w <= rect.h) {
            const band = @min(row_sum / rect.w, rect.h);
            if (band <= 0) return rect;
            var cursor = rect.x;
            var i = start;
            while (i < end) : (i += 1) {
                const child = order[i];
                const w = @as(f64, @floatFromInt(self.sizeOf(child))) * scale / band;
                const cell = RectF{
                    .x = cursor,
                    .y = rect.y,
                    .w = @min(w, rect.x + rect.w - cursor),
                    .h = band,
                };
                try self.place(child, cell, surface, height, false);
                cursor += w;
            }
            return .{ .x = rect.x, .y = rect.y + band, .w = rect.w, .h = rect.h - band };
        }

        const band = @min(row_sum / rect.h, rect.w);
        if (band <= 0) return rect;
        var cursor = rect.y;
        var i = start;
        while (i < end) : (i += 1) {
            const child = order[i];
            const h = @as(f64, @floatFromInt(self.sizeOf(child))) * scale / band;
            const cell = RectF{
                .x = rect.x,
                .y = cursor,
                .w = band,
                .h = @min(h, rect.y + rect.h - cursor),
            };
            try self.place(child, cell, surface, height, false);
            cursor += h;
        }
        return .{ .x = rect.x + band, .y = rect.y, .w = rect.w - band, .h = rect.h };
    }

    fn paint(self: *Renderer, index: u32, rect: RectF, surface: Surface) Error!void {
        const canvas = self.canvas;
        const x0: i64 = @intFromFloat(@round(rect.x));
        const y0: i64 = @intFromFloat(@round(rect.y));
        const x1: i64 = @intFromFloat(@round(rect.x + rect.w));
        const y1: i64 = @intFromFloat(@round(rect.y + rect.h));

        const cx0: u32 = @intCast(std.math.clamp(x0, 0, @as(i64, canvas.width)));
        const cy0: u32 = @intCast(std.math.clamp(y0, 0, @as(i64, canvas.height)));
        const cx1: u32 = @intCast(std.math.clamp(x1, 0, @as(i64, canvas.width)));
        const cy1: u32 = @intCast(std.math.clamp(y1, 0, @as(i64, canvas.height)));
        if (cx1 <= cx0 or cy1 <= cy0) return;

        try self.cells.append(self.allocator, .{
            .node = index,
            .x = @intCast(cx0),
            .y = @intCast(cy0),
            .w = @intCast(cx1 - cx0),
            .h = @intCast(cy1 - cy0),
        });

        const base = self.colorOf(index);
        const ambient = self.opts.ambient;
        const diffuse = 1.0 - ambient;
        const gain = self.opts.brightness;
        const lx = self.light[0];
        const ly = self.light[1];
        const lz = self.light[2];

        var y = cy0;
        while (y < cy1) : (y += 1) {
            const fy: f64 = @as(f64, @floatFromInt(y)) + 0.5;
            const ny = -(2.0 * surface[1] * fy + surface[3]);
            const row = y * canvas.width;
            var x = cx0;
            while (x < cx1) : (x += 1) {
                const fx: f64 = @as(f64, @floatFromInt(x)) + 0.5;
                const nx = -(2.0 * surface[0] * fx + surface[2]);
                const cosa = (nx * lx + ny * ly + lz) / @sqrt(nx * nx + ny * ny + 1.0);
                var intensity = (ambient + diffuse * cosa) * gain;
                if (intensity < 0) intensity = 0;
                if (intensity > 1) intensity = 1;
                canvas.pixels[row + x] = base.scaled(intensity);
                canvas.hits[row + x] = index;
            }
        }
    }

    fn colorOf(self: *const Renderer, index: u32) Rgba {
        const node = self.tree.get(index);
        if (node.kind == .dir and !node.flags.bundle) return extensions.directory_color;
        // Ranking only exists once the walk has finished. Until then colour by
        // the extension itself, so a scan in progress still reads as a map
        // rather than a grey field.
        const table = self.table orelse return extensions.provisionalColor(self.tree.name(index));
        return table.colorFor(node.ext_id);
    }
};

const Ranking = struct {
    tree: *const Tree,
    metric: model.Metric,

    fn lessThan(self: Ranking, a: u32, b: u32) bool {
        const sa = self.tree.sizeFor(a, self.metric);
        const sb = self.tree.sizeFor(b, self.metric);
        if (sa != sb) return sa > sb;
        return a < b;
    }
};

/// Worst aspect ratio in a row of areas laid along a side of length `side`.
fn worst(sum: f64, min_area: f64, max_area: f64, side: f64) f64 {
    if (sum <= 0 or side <= 0 or min_area <= 0) return std.math.inf(f64);
    const s2 = sum * sum;
    const w2 = side * side;
    return @max(w2 * max_area / s2, s2 / (w2 * min_area));
}

/// Add one parabolic ridge over `rect` to the accumulated cushion surface.
fn addRidge(rect: RectF, surface: *Surface, height: f64) void {
    const h4 = 4.0 * height;
    if (rect.w > 0) {
        const wf = h4 / rect.w;
        surface[2] += wf * (rect.x + rect.x + rect.w);
        surface[0] -= wf;
    }
    if (rect.h > 0) {
        const hf = h4 / rect.h;
        surface[3] += hf * (rect.y + rect.y + rect.h);
        surface[1] -= hf;
    }
}

// ---------------------------------------------------------------------------

test "render tiles the canvas and hit testing finds the drawn cells" {
    const scan = @import("scan.zig");
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = &[_]u8{0} ** 60000 });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/mid.txt", .data = &[_]u8{0} ** 30000 });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/small.txt", .data = &[_]u8{0} ** 10000 });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try scan.testTmpPath(&tmp, &root_buf);

    var tree = try model.Tree.init(allocator);
    defer tree.deinit();
    var scanner = scan.Scanner.init(allocator, &tree, .{ .threads = 1 });
    defer scanner.deinit();
    try scanner.start(root);
    scanner.finish();

    var table = try extensions.build(allocator, &tree, true, .physical);
    defer table.deinit();

    var canvas = try Canvas.init(allocator, 200, 100);
    defer canvas.deinit();
    var renderer = Renderer.init(allocator, &tree, &table, &canvas, .{});
    defer renderer.deinit();
    try renderer.render(tree.root);

    try std.testing.expect(renderer.cells.items.len >= 3);

    // Every pixel belongs to some node: the layout leaves no gaps.
    for (canvas.hits) |hit| try std.testing.expect(hit != model.none);

    // Cell areas are proportional to file sizes, so the biggest file must own
    // roughly half the canvas (60000 of 100000 bytes).
    var big_pixels: usize = 0;
    var big_index: u32 = model.none;
    var i: u32 = 0;
    while (i < tree.childCount(tree.root)) : (i += 1) {
        const child = tree.sortedChild(tree.root, i);
        if (std.mem.eql(u8, tree.name(child), "big.bin")) big_index = child;
    }
    try std.testing.expect(big_index != model.none);
    for (canvas.hits) |hit| {
        if (hit == big_index) big_pixels += 1;
    }
    const fraction = @as(f64, @floatFromInt(big_pixels)) / @as(f64, @floatFromInt(canvas.hits.len));
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), fraction, 0.03);

    // Hit testing agrees with the recorded cells.
    for (renderer.cells.items) |cell| {
        const probe = canvas.nodeAt(cell.x + @divTrunc(cell.w, 2), cell.y + @divTrunc(cell.h, 2));
        try std.testing.expect(probe != null);
    }
    try std.testing.expect(canvas.nodeAt(-1, 0) == null);
    try std.testing.expect(canvas.nodeAt(0, 100) == null);
}

test "worst aspect ratio prefers squarer rows" {
    // A single square cell in a unit-ish row is the ideal: ratio 1.
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), worst(1, 1, 1, 1), 1e-9);
    // A long thin cell scores worse than a square one.
    try std.testing.expect(worst(1, 0.1, 0.9, 1) > worst(1, 0.5, 0.5, 1));
}

test "ridge is symmetric about the rectangle centre" {
    var s: Surface = .{ 0, 0, 0, 0 };
    const rect = RectF{ .x = 0, .y = 0, .w = 100, .h = 100 };
    addRidge(rect, &s, 0.5);
    // Surface height is s0*x^2 + s2*x; the peak sits where the derivative is 0.
    const peak_x = -s[2] / (2 * s[0]);
    const peak_y = -s[3] / (2 * s[1]);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), peak_x, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), peak_y, 1e-9);
}
