//! The scanned tree.
//!
//! Nodes live in one flat, index-addressed array. A directory's children are a
//! contiguous run, because `getattrlistbulk` hands us every entry of a
//! directory before we ever descend into one of them. Two consequences fall
//! out of that, and the rest of the program leans on both:
//!
//!   * a child's index is always greater than its parent's, so subtree sizes
//!     aggregate in a single backwards pass with no recursion and no stack;
//!   * the treemap and the outline view address children as `off + i`, so
//!     neither needs a per-node allocation.

const std = @import("std");
const builtin = @import("builtin");

pub const none: u32 = std.math.maxInt(u32);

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

    pub fn internName(self: *Tree, bytes: []const u8) struct { off: u32, len: u16 } {
        const clipped = bytes[0..@min(bytes.len, std.math.maxInt(u16))];
        const off = self.names.allocRun(clipped.len) orelse return .{ .off = 0, .len = 0 };
        @memcpy(self.names.base[off .. off + clipped.len], clipped);
        return .{ .off = off, .len = @intCast(clipped.len) };
    }

    pub fn childIndex(self: *const Tree, parent: u32, i: u32) u32 {
        return self.nodes.at(parent).children_off + i;
    }

    pub fn childCount(self: *const Tree, i: u32) u32 {
        return self.nodes.at(i).children_len;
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

    /// Propagate leaf sizes and counts up to every ancestor.
    ///
    /// Runs backwards over the node array. Because a directory is always
    /// allocated before its children, index order is a topological order, so
    /// one descending pass fully accumulates every subtree.
    pub fn aggregate(self: *Tree) void {
        const all = self.nodes.items();
        var i: usize = all.len;
        while (i > 1) {
            i -= 1;
            const child = all[i];
            const p = child.parent;
            if (p == none or p >= all.len) continue;
            const parent = &all[p];
            parent.logical += child.logical;
            parent.physical += child.physical;
            parent.file_count += child.file_count;
            parent.dir_count += child.dir_count;
        }
    }

    /// Build the display order for every directory. Call after `aggregate`,
    /// since it sorts on the accumulated subtree size.
    pub fn sortChildren(self: *Tree) void {
        const nodes = self.nodes.items();
        _ = self.order.allocRun(nodes.len) orelse return;
        for (nodes) |n| {
            if (n.children_len == 0) continue;
            const slots = self.order.base[n.children_off .. n.children_off + n.children_len];
            for (slots, 0..) |*slot, k| slot.* = n.children_off + @as(u32, @intCast(k));
            std.sort.pdq(u32, slots, nodes, descendingBySize);
        }
    }

    fn descendingBySize(nodes: []Node, a: u32, b: u32) bool {
        const na = nodes[a];
        const nb = nodes[b];
        if (na.logical != nb.logical) return na.logical > nb.logical;
        // Ties are common among empty files; keep directory order stable.
        return a < b;
    }

    /// `i`-th child of `parent` in display order (largest first).
    pub fn sortedChild(self: *const Tree, parent: u32, i: u32) u32 {
        const n = self.nodes.at(parent);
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

test "aggregate sums subtree sizes bottom up" {
    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();

    // root -> [a(dir), f1(file 100)] ; a -> [f2(file 20), f3(file 5)]
    const root = tree.nodes.allocRun(1).?;
    tree.root = root;
    const l1 = tree.nodes.allocRun(2).?;
    const l2 = tree.nodes.allocRun(2).?;

    tree.nodes.at(root).* = .{
        .logical = 0,       .physical = 0,     .children_off = l1, .children_len = 2,
        .parent = none,     .name_off = 0,     .name_len = 0,      .ext_id = 0,
        .kind = .dir,       .flags = .{},      .depth = 0,         .file_count = 0,
        .dir_count = 0,
    };
    tree.nodes.at(l1).* = .{
        .logical = 0,       .physical = 0,     .children_off = l2, .children_len = 2,
        .parent = root,     .name_off = 0,     .name_len = 0,      .ext_id = 0,
        .kind = .dir,       .flags = .{},      .depth = 1,         .file_count = 0,
        .dir_count = 1,
    };
    tree.nodes.at(l1 + 1).* = .{
        .logical = 100,     .physical = 128,   .children_off = 0,  .children_len = 0,
        .parent = root,     .name_off = 0,     .name_len = 0,      .ext_id = 0,
        .kind = .file,      .flags = .{},      .depth = 1,         .file_count = 1,
        .dir_count = 0,
    };
    tree.nodes.at(l2).* = .{
        .logical = 20,      .physical = 32,    .children_off = 0,  .children_len = 0,
        .parent = l1,       .name_off = 0,     .name_len = 0,      .ext_id = 0,
        .kind = .file,      .flags = .{},      .depth = 2,         .file_count = 1,
        .dir_count = 0,
    };
    tree.nodes.at(l2 + 1).* = .{
        .logical = 5,       .physical = 8,     .children_off = 0,  .children_len = 0,
        .parent = l1,       .name_off = 0,     .name_len = 0,      .ext_id = 0,
        .kind = .file,      .flags = .{},      .depth = 2,         .file_count = 1,
        .dir_count = 0,
    };

    tree.aggregate();

    try std.testing.expectEqual(@as(u64, 125), tree.get(root).logical);
    try std.testing.expectEqual(@as(u64, 168), tree.get(root).physical);
    try std.testing.expectEqual(@as(u32, 3), tree.get(root).file_count);
    try std.testing.expectEqual(@as(u64, 25), tree.get(l1).logical);
    try std.testing.expectEqual(@as(u32, 2), tree.get(l1).file_count);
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
