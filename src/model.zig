//! The scanned tree.
//!
//! Nodes live in one flat, index-addressed array. A directory's children are a
//! contiguous run, because `getattrlistbulk` hands us every entry of a
//! directory before we ever descend into one of them. Two consequences fall
//! out of that, and the rest of the program leans on both:
//!
//!   * a child's index is always greater than its parent's, so a run is always
//!     written before anything descends into it;
//!   * the treemap and the outline view address children as `off + i`, so
//!     neither needs a per-node allocation.

const std = @import("std");
const builtin = @import("builtin");

pub const none: u32 = std.math.maxInt(u32);

/// Which number drives sizes, sorting and the map.
///
/// Physical is the default: it is what the volume actually gives up. Logical
/// counts what files claim, which sparse files inflate wildly — a Docker disk
/// image reports a terabyte while occupying a few dozen gigabytes.
pub const Metric = enum { physical, logical };

/// What the outline is ordered by. Size keys use `Metric`; the rest are the
/// other columns a user can click.
pub const SortKey = union(enum) {
    size: Metric,
    name,
    files,
    items,
};

pub const Kind = enum(u8) {
    dir = 0,
    file = 1,
    symlink = 2,
    other = 3,
};

pub const Flags = packed struct(u8) {
    /// A directory presented as a single item: .app, .photoslibrary, ...
    bundle: bool = false,
    /// Could not be opened (usually TCC or plain permissions).
    unreadable: bool = false,
    /// Lives on a different device than the scan root; not descended into.
    mount_point: bool = false,
    /// Somewhere below a bundle. Such nodes are already accounted for by the
    /// bundle itself, so per-extension totals must not count them again.
    in_bundle: bool = false,
    /// Another name for the same inode was counted first; this one contributes
    /// zero so hard links are not totalled twice.
    hard_link_copy: bool = false,
    _pad: u3 = 0,
};

pub const Node = extern struct {
    /// Sum of `st_size` over the subtree.
    logical: u64,
    /// Sum of allocated blocks over the subtree. Smaller than `logical` for
    /// sparse files and APFS clones, larger for tiny files that still occupy a
    /// full allocation block.
    physical: u64,
    children_off: u32,
    children_len: u32,
    parent: u32,
    name_off: u32,
    name_len: u16,
    ext_id: u16,
    kind: Kind,
    flags: Flags,
    depth: u16,
    /// Files in the subtree, excluding directories.
    file_count: u32,
    dir_count: u32,

    pub fn isDir(self: Node) bool {
        return self.kind == .dir;
    }

    /// Whether the UI stops here. Bundles are directories, but by default a
    /// `.app` reads as one item to the user rather than a tree of thousands.
    pub fn isLeafForDisplay(self: Node, bundles_opaque: bool) bool {
        if (self.kind != .dir) return true;
        if (bundles_opaque and self.flags.bundle) return true;
        return self.children_len == 0;
    }
};

comptime {
    std.debug.assert(@sizeOf(Node) == 48);
}

/// A growable array backed by one big anonymous mapping.
///
/// The reservation is address space, not memory: pages commit as they are
/// first touched. That buys a stable base pointer, so indices stay valid while
/// worker threads append concurrently, with no locking and no realloc.
pub fn Reserve(comptime T: type) type {
    return struct {
        const Self = @This();

        base: [*]T,
        raw: []align(std.heap.page_size_min) u8,
        capacity: usize,
        len: std.atomic.Value(usize),

        pub fn init(capacity: usize) !Self {
            const bytes = capacity * @sizeOf(T);
            const raw = try std.posix.mmap(
                null,
                bytes,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
            return .{
                .base = @ptrCast(@alignCast(raw.ptr)),
                .raw = raw,
                .capacity = capacity,
                .len = .init(0),
            };
        }

        pub fn deinit(self: *Self) void {
            std.posix.munmap(self.raw);
            self.* = undefined;
        }

        /// Reserve `n` contiguous slots. Returns the index of the first, or
        /// null when the reservation is exhausted.
        pub fn allocRun(self: *Self, n: usize) ?u32 {
            const start = self.len.fetchAdd(n, .monotonic);
            if (start + n > self.capacity) {
                _ = self.len.fetchSub(n, .monotonic);
                return null;
            }
            return @intCast(start);
        }

        pub fn count(self: *const Self) usize {
            return self.len.load(.acquire);
        }

        pub fn at(self: *const Self, i: u32) *T {
            return &self.base[i];
        }

        pub fn items(self: *const Self) []T {
            return self.base[0..self.len.load(.acquire)];
        }

        pub fn run(self: *const Self, off: u32, n: u32) []T {
            return self.base[off .. off + n];
        }
    };
}

/// Ceilings chosen so the reservation stays comfortably inside a 64-bit
/// address space while covering volumes far larger than anything realistic.
const max_nodes = 96 * 1024 * 1024; // 96M nodes -> 4.5 GiB of address space
const max_name_bytes = 3 * 1024 * 1024 * 1024; // 3 GiB of names

pub const Tree = struct {
    nodes: Reserve(Node),
    names: Reserve(u8),
    /// Children of every directory, largest first.
    ///
    /// Sorting the node array itself is not an option: every node addresses its
    /// parent by index, so permuting the array would invalidate the whole tree.
    /// Instead `order[children_off .. children_off + children_len]` holds that
    /// directory's child indices in display order. Child runs are disjoint and
    /// tile the array, so this needs no extra offset field.
    order: Reserve(u32),
    root: u32 = none,
    root_path: []u8 = &.{},
    /// Device of the scan root; used to stop at mount points.
    root_dev: i32 = 0,
    /// Key and direction the display order was built for.
    sort_key: SortKey = .{ .size = .physical },
    sort_ascending: bool = false,
    /// Whether `order` has been built. Until then children are displayed in
    /// directory order, since a scan in progress has no stable ranking.
    sorted: bool = false,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) !Tree {
        return .{
            .nodes = try Reserve(Node).init(max_nodes),
            .names = try Reserve(u8).init(max_name_bytes),
            .order = try Reserve(u32).init(max_nodes),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Tree) void {
        if (self.root_path.len != 0) self.allocator.free(self.root_path);
        self.nodes.deinit();
        self.names.deinit();
        self.order.deinit();
    }

    pub fn get(self: *const Tree, i: u32) *Node {
        return self.nodes.at(i);
    }

    pub fn name(self: *const Tree, i: u32) []const u8 {
        const n = self.nodes.at(i);
        return self.names.base[n.name_off .. n.name_off + n.name_len];
    }

    /// A span in the name pool.
    pub const Name = struct { off: u32, len: u16 };

    pub fn internName(self: *Tree, bytes: []const u8) Name {
        const clipped = bytes[0..@min(bytes.len, std.math.maxInt(u16))];
        const off = self.names.allocRun(clipped.len) orelse return .{ .off = 0, .len = 0 };
        @memcpy(self.names.base[off .. off + clipped.len], clipped);
        return .{ .off = off, .len = @intCast(clipped.len) };
    }

    pub fn childIndex(self: *const Tree, parent: u32, i: u32) u32 {
        return self.nodes.at(parent).children_off + i;
    }

    /// Number of children visible to a reader.
    ///
    /// A worker fills a child run before publishing its length, and this loads
    /// that length with acquire ordering, so a concurrent reader either sees no
    /// children or sees fully written ones.
    pub fn childCount(self: *const Tree, i: u32) u32 {
        return @atomicLoad(u32, &self.nodes.at(i).children_len, .acquire);
    }

    /// Publish a filled child run. Must be the last write a worker makes.
    pub fn publishChildren(self: *Tree, i: u32, off: u32, len: u32) void {
        const node = self.nodes.at(i);
        node.children_off = off;
        @atomicStore(u32, &node.children_len, len, .release);
    }

    /// Absolute filesystem path of a node, written into `buf`.
    ///
    /// Walks to the root collecting name spans, then emits them in order. The
    /// tree stores no paths; depth is small enough that rebuilding on demand
    /// is cheaper than keeping millions of strings alive.
    pub fn pathOf(self: *const Tree, index: u32, buf: []u8) error{NameTooLong}![]u8 {
        var stack: [256]u32 = undefined;
        var depth: usize = 0;
        var cur = index;
        while (cur != self.root and cur != none) {
            if (depth == stack.len) return error.NameTooLong;
            stack[depth] = cur;
            depth += 1;
            cur = self.nodes.at(cur).parent;
        }

        var len: usize = 0;
        const root_path = self.root_path;
        if (root_path.len > buf.len) return error.NameTooLong;
        @memcpy(buf[0..root_path.len], root_path);
        len = root_path.len;

        while (depth > 0) {
            depth -= 1;
            const seg = self.name(stack[depth]);
            const need = @intFromBool(len == 0 or buf[len - 1] != '/') + seg.len;
            if (len + need > buf.len) return error.NameTooLong;
            if (len == 0 or buf[len - 1] != '/') {
                buf[len] = '/';
                len += 1;
            }
            @memcpy(buf[len .. len + seg.len], seg);
            len += seg.len;
        }
        return buf[0..len];
    }

    /// What a newly discovered batch of entries contributes to its ancestors.
    pub const Delta = struct {
        logical: u64 = 0,
        physical: u64 = 0,
        files: u32 = 0,
        dirs: u32 = 0,

        pub fn isZero(self: Delta) bool {
            return self.logical == 0 and self.physical == 0 and
                self.files == 0 and self.dirs == 0;
        }
    };

    /// Add `delta` to `index` and every one of its ancestors.
    ///
    /// Totals accumulate as the walk discovers entries rather than in a pass at
    /// the end, so every node holds a valid running total at all times and the
    /// UI can draw a scan while it is still going. Ancestor chains are short,
    /// and the adds are atomic because sibling directories are walked by
    /// different threads.
    pub fn propagate(self: *Tree, index: u32, delta: Delta) void {
        if (delta.isZero()) return;
        var cur = index;
        while (cur != none) {
            const node = self.nodes.at(cur);
            if (delta.logical != 0) _ = @atomicRmw(u64, &node.logical, .Add, delta.logical, .monotonic);
            if (delta.physical != 0) _ = @atomicRmw(u64, &node.physical, .Add, delta.physical, .monotonic);
            if (delta.files != 0) _ = @atomicRmw(u32, &node.file_count, .Add, delta.files, .monotonic);
            if (delta.dirs != 0) _ = @atomicRmw(u32, &node.dir_count, .Add, delta.dirs, .monotonic);
            cur = node.parent;
        }
    }

    /// Build the display order for every directory. Call once the walk has
    /// finished, since it ranks on accumulated subtree size.
    pub fn sortChildren(self: *Tree, key: SortKey, ascending: bool) void {
        const nodes = self.nodes.items();
        if (!self.sorted) {
            _ = self.order.allocRun(nodes.len) orelse return;
        }
        const ctx = SortContext{
            .nodes = nodes,
            .names = self.names.base,
            .key = key,
            .ascending = ascending,
        };
        for (nodes) |n| {
            if (n.children_len == 0) continue;
            const slots = self.order.base[n.children_off .. n.children_off + n.children_len];
            for (slots, 0..) |*slot, k| slot.* = n.children_off + @as(u32, @intCast(k));
            std.sort.pdq(u32, slots, ctx, SortContext.lessThan);
        }
        self.sort_key = key;
        self.sort_ascending = ascending;
        self.sorted = true;
    }

    pub const SortContext = struct {
        nodes: []Node,
        names: [*]u8,
        key: SortKey,
        ascending: bool,

        pub fn nameOf(self: SortContext, i: u32) []const u8 {
            const n = self.nodes[i];
            return self.names[n.name_off .. n.name_off + n.name_len];
        }

        /// Orders on the key alone: no direction, no tie-breaking.
        pub fn compare(self: SortContext, a: u32, b: u32) std.math.Order {
            return switch (self.key) {
                .name => std.ascii.orderIgnoreCase(self.nameOf(a), self.nameOf(b)),
                .files => std.math.order(self.nodes[a].file_count, self.nodes[b].file_count),
                .items => std.math.order(self.nodes[a].children_len, self.nodes[b].children_len),
                .size => |metric| switch (metric) {
                    .physical => std.math.order(self.nodes[a].physical, self.nodes[b].physical),
                    .logical => std.math.order(self.nodes[a].logical, self.nodes[b].logical),
                },
            };
        }

        pub fn lessThan(self: SortContext, a: u32, b: u32) bool {
            const order = self.compare(a, b);
            // Ties break on index, never on direction. Flipping them too would
            // make `lessThan(x, x)` true and break the ordering contract the
            // sort relies on.
            if (order == .eq) return a < b;
            return if (self.ascending) order == .lt else order == .gt;
        }
    };

    /// Totals read atomically, so the UI can display a tree that worker
    /// threads are still adding to.
    pub const Totals = struct {
        logical: u64,
        physical: u64,
        files: u32,
        dirs: u32,
    };

    pub fn sizeFor(self: *const Tree, index: u32, metric: Metric) u64 {
        const node = self.nodes.at(index);
        return switch (metric) {
            .physical => @atomicLoad(u64, &node.physical, .monotonic),
            .logical => @atomicLoad(u64, &node.logical, .monotonic),
        };
    }

    pub fn totalsOf(self: *const Tree, index: u32) Totals {
        const node = self.nodes.at(index);
        return .{
            .logical = @atomicLoad(u64, &node.logical, .monotonic),
            .physical = @atomicLoad(u64, &node.physical, .monotonic),
            .files = @atomicLoad(u32, &node.file_count, .monotonic),
            .dirs = @atomicLoad(u32, &node.dir_count, .monotonic),
        };
    }

    /// The whole display-order run for a directory, or null while unsorted.
    pub fn orderSlice(self: *const Tree, parent: u32) ?[]const u32 {
        if (!self.sorted) return null;
        const n = self.nodes.at(parent);
        return self.order.base[n.children_off .. n.children_off + n.children_len];
    }

    /// `i`-th child of `parent` in display order (largest first).
    ///
    /// Falls back to directory order while a scan is running: sizes are still
    /// moving, so there is no ranking to honour yet.
    pub fn sortedChild(self: *const Tree, parent: u32, i: u32) u32 {
        const n = self.nodes.at(parent);
        if (!self.sorted) return n.children_off + i;
        return self.order.base[n.children_off + i];
    }
};

test "reserve hands out disjoint runs" {
    var r = try Reserve(u32).init(1024);
    defer r.deinit();
    const a = r.allocRun(10).?;
    const b = r.allocRun(10).?;
    try std.testing.expect(b >= a + 10);
    try std.testing.expectEqual(@as(usize, 20), r.count());
}

test "reserve refuses to overrun its reservation" {
    var r = try Reserve(u32).init(16);
    defer r.deinit();
    _ = r.allocRun(16).?;
    try std.testing.expect(r.allocRun(1) == null);
    // A failed run must not consume capacity.
    try std.testing.expectEqual(@as(usize, 16), r.count());
}

test "propagate accumulates into every ancestor" {
    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();

    // root -> a(dir) -> b(dir); files land at each level.
    const root = tree.nodes.allocRun(1).?;
    tree.root = root;
    const a = tree.nodes.allocRun(1).?;
    const b = tree.nodes.allocRun(1).?;
    for ([_]u32{ root, a, b }) |i| tree.nodes.at(i).* = std.mem.zeroes(Node);
    tree.nodes.at(root).parent = none;
    tree.nodes.at(a).parent = root;
    tree.nodes.at(b).parent = a;

    tree.propagate(a, .{ .logical = 100, .physical = 128, .files = 1, .dirs = 1 });
    tree.propagate(b, .{ .logical = 25, .physical = 32, .files = 2, .dirs = 0 });

    try std.testing.expectEqual(@as(u64, 125), tree.get(root).logical);
    try std.testing.expectEqual(@as(u64, 160), tree.get(root).physical);
    try std.testing.expectEqual(@as(u32, 3), tree.get(root).file_count);
    try std.testing.expectEqual(@as(u32, 1), tree.get(root).dir_count);

    try std.testing.expectEqual(@as(u64, 125), tree.get(a).logical);
    try std.testing.expectEqual(@as(u32, 3), tree.get(a).file_count);

    // The deepest node only holds what was added at or below it.
    try std.testing.expectEqual(@as(u64, 25), tree.get(b).logical);
    try std.testing.expectEqual(@as(u32, 2), tree.get(b).file_count);
}

test "children are only visible once published" {
    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();
    const root = tree.nodes.allocRun(1).?;
    tree.root = root;
    tree.nodes.at(root).* = std.mem.zeroes(Node);

    try std.testing.expectEqual(@as(u32, 0), tree.childCount(root));
    const run = tree.nodes.allocRun(3).?;
    // Still invisible: the run exists but has not been published.
    try std.testing.expectEqual(@as(u32, 0), tree.childCount(root));
    tree.publishChildren(root, run, 3);
    try std.testing.expectEqual(@as(u32, 3), tree.childCount(root));
    // Unsorted trees address children directly.
    try std.testing.expectEqual(run + 1, tree.sortedChild(root, 1));
}

test "pathOf rebuilds an absolute path from the tree" {
    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();
    tree.root_path = try tree.allocator.dupe(u8, "/Users/x");

    const root = tree.nodes.allocRun(1).?;
    tree.root = root;
    const kids = tree.nodes.allocRun(1).?;
    const grand = tree.nodes.allocRun(1).?;

    const rn = tree.internName("x");
    const an = tree.internName("Documents");
    const bn = tree.internName("notes.txt");

    tree.nodes.at(root).* = std.mem.zeroes(Node);
    tree.nodes.at(root).* .parent = none;
    tree.nodes.at(root).name_off = rn.off;
    tree.nodes.at(root).name_len = rn.len;

    tree.nodes.at(kids).* = std.mem.zeroes(Node);
    tree.nodes.at(kids).parent = root;
    tree.nodes.at(kids).name_off = an.off;
    tree.nodes.at(kids).name_len = an.len;

    tree.nodes.at(grand).* = std.mem.zeroes(Node);
    tree.nodes.at(grand).parent = kids;
    tree.nodes.at(grand).name_off = bn.off;
    tree.nodes.at(grand).name_len = bn.len;

    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("/Users/x", try tree.pathOf(root, &buf));
    try std.testing.expectEqualStrings("/Users/x/Documents", try tree.pathOf(kids, &buf));
    try std.testing.expectEqualStrings("/Users/x/Documents/notes.txt", try tree.pathOf(grand, &buf));
}

test "sorting honours key, direction and ties" {
    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();

    const root = tree.nodes.allocRun(1).?;
    tree.root = root;
    tree.nodes.at(root).* = std.mem.zeroes(Node);
    tree.nodes.at(root).parent = none;
    tree.nodes.at(root).kind = .dir;

    const sizes = [_]u64{ 50, 300, 300, 10 };
    const names = [_][]const u8{ "delta", "alpha", "charlie", "bravo" };
    const run = tree.nodes.allocRun(sizes.len).?;
    for (sizes, names, 0..) |size, name, i| {
        const index = run + @as(u32, @intCast(i));
        const interned = tree.internName(name);
        tree.nodes.at(index).* = std.mem.zeroes(Node);
        tree.nodes.at(index).parent = root;
        tree.nodes.at(index).kind = .file;
        tree.nodes.at(index).physical = size;
        tree.nodes.at(index).name_off = interned.off;
        tree.nodes.at(index).name_len = interned.len;
    }
    tree.publishChildren(root, run, sizes.len);

    tree.sortChildren(.{ .size = .physical }, false);
    try std.testing.expectEqualStrings("alpha", tree.name(tree.sortedChild(root, 0)));
    try std.testing.expectEqualStrings("charlie", tree.name(tree.sortedChild(root, 1)));
    try std.testing.expectEqualStrings("delta", tree.name(tree.sortedChild(root, 2)));
    try std.testing.expectEqualStrings("bravo", tree.name(tree.sortedChild(root, 3)));

    tree.sortChildren(.{ .size = .physical }, true);
    try std.testing.expectEqualStrings("bravo", tree.name(tree.sortedChild(root, 0)));
    try std.testing.expectEqualStrings("delta", tree.name(tree.sortedChild(root, 1)));

    tree.sortChildren(.name, true);
    try std.testing.expectEqualStrings("alpha", tree.name(tree.sortedChild(root, 0)));
    try std.testing.expectEqualStrings("bravo", tree.name(tree.sortedChild(root, 1)));
    try std.testing.expectEqualStrings("charlie", tree.name(tree.sortedChild(root, 2)));
    try std.testing.expectEqualStrings("delta", tree.name(tree.sortedChild(root, 3)));

    tree.sortChildren(.name, false);
    try std.testing.expectEqualStrings("delta", tree.name(tree.sortedChild(root, 0)));

    // Comparing an element with itself must never report "less than".
    const ctx = Tree.SortContext{
        .nodes = tree.nodes.items(),
        .names = tree.names.base,
        .key = .{ .size = .physical },
        .ascending = true,
    };
    try std.testing.expect(!ctx.lessThan(run, run));
}
