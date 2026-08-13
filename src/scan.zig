//! Parallel directory walker.
//!
//! Uses `getattrlistbulk`, which returns a whole batch of directory entries
//! *with* their sizes in one syscall. The obvious alternative, `readdir` plus
//! an `fstatat` per entry, costs one syscall per file; on a home directory with
//! a few hundred thousand files that difference dominates the scan.
//!
//! Work is one queue of directory node indices. A directory's entries are read
//! by a single thread, so its children can be written as one contiguous run
//! (see `model.zig`); only the bump allocation and the queue are shared.

const std = @import("std");
const model = @import("model.zig");
const sync = @import("sync.zig");

const Tree = model.Tree;
const Node = model.Node;
const Kind = model.Kind;
const Flags = model.Flags;
const none = model.none;

// ---------------------------------------------------------------------------
// <sys/attr.h>
// ---------------------------------------------------------------------------

const ATTR_BIT_MAP_COUNT: u16 = 5;
const ATTR_CMN_RETURNED_ATTRS: u32 = 0x80000000;
const ATTR_CMN_NAME: u32 = 0x00000001;
const ATTR_CMN_OBJTYPE: u32 = 0x00000008;
const ATTR_CMN_FILEID: u32 = 0x02000000;
const ATTR_FILE_LINKCOUNT: u32 = 0x00000001;
const ATTR_FILE_TOTALSIZE: u32 = 0x00000002;
const ATTR_FILE_ALLOCSIZE: u32 = 0x00000004;

/// `enum vtype` from <sys/vnode.h>
const VREG: u32 = 1;
const VDIR: u32 = 2;
const VLNK: u32 = 5;

const AttrList = extern struct {
    bitmapcount: u16,
    reserved: u16 = 0,
    commonattr: u32 = 0,
    volattr: u32 = 0,
    dirattr: u32 = 0,
    fileattr: u32 = 0,
    forkattr: u32 = 0,
};

extern "c" fn getattrlistbulk(
    fd: c_int,
    alist: *AttrList,
    attr_buf: ?*anyopaque,
    buf_size: usize,
    options: u64,
) c_int;

/// `std.c.stat` is unresolvable on arm64 macOS in 0.16 (the std lookup table
/// only maps the x86_64 `$INODE64` variant), so bind the plain symbol here.
extern "c" fn stat(noalias path: [*:0]const u8, noalias out: *std.c.Stat) c_int;

/// Byte offsets within one returned entry.
///
/// Attributes are emitted in a fixed order but only when they apply, so entry
/// size varies: a directory carries no `ATTR_FILE_*` and its entry is shorter
/// than a file's. `ATTR_CMN_RETURNED_ATTRS` reports exactly which attributes
/// are present, and the name is located through its `attrreference_t` offset,
/// so nothing here assumes a fixed tail. The fields are packed, not aligned,
/// hence the unaligned reads.
const off_length = 0; // u32  total entry length
const off_returned = 4; // attribute_set_t: commonattr, vol, dir, file, fork
const off_returned_fileattr = off_returned + 12;
const off_name_ref = 24; // attrreference_t { i32 offset, u32 length }
const off_objtype = 32; // u32  fsobj_type_t
const off_returned_commonattr = off_returned;
/// Attributes after `ATTR_CMN_OBJTYPE`, in ascending bit order.
const off_variable = 36;
const min_entry_len = off_variable;

// ---------------------------------------------------------------------------

pub const Options = struct {
    /// Descend past mount points. Off by default: scanning `/` would otherwise
    /// pull in every attached volume through /System/Volumes and /Volumes.
    cross_mounts: bool = false,
    threads: ?usize = null,
    /// Entry names to skip, matched exactly at any depth. Intended for
    /// producing screenshots of a real machine without putting private folder
    /// names in them; it makes totals incomplete, so it is not a general
    /// filtering feature.
    exclude: []const []const u8 = &.{},
};

pub const Progress = struct {
    dirs: std.atomic.Value(u64) = .init(0),
    files: std.atomic.Value(u64) = .init(0),
    bytes: std.atomic.Value(u64) = .init(0),
    unreadable: std.atomic.Value(u64) = .init(0),
    finished: std.atomic.Value(bool) = .init(false),
};

/// Directories whose contents are one logical item to the user. Scanned for
/// their true size, but drawn and expanded as a leaf.
const bundle_suffixes = [_][]const u8{
    ".app",           ".framework",     ".bundle",     ".plugin",
    ".kext",          ".xpc",           ".appex",      ".photoslibrary",
    ".fcpbundle",     ".imovielibrary", ".theater",    ".musiclibrary",
    ".tvlibrary",     ".photolibrary",  ".rtfd",       ".pages",
    ".numbers",       ".key",           ".sparsebundle", ".xcodeproj",
    ".xcworkspace",   ".playground",    ".scptd",      ".download",
    ".logicx",        ".band",          ".aplibrary",  ".dvdproj",
};

pub fn isBundleName(name: []const u8) bool {
    for (bundle_suffixes) |suffix| {
        if (name.len > suffix.len and std.ascii.endsWithIgnoreCase(name, suffix)) return true;
    }
    return false;
}

/// Interns entry names into the tree's name pool.
///
/// Filesystem names repeat enormously — every bundle has a `Contents`, every
/// package a `package.json` — and storing each occurrence separately made names
/// the second largest cost in a scan, ahead of everything but the nodes.
///
/// Sharded by hash: a name always lands in the same shard, so one lock per
/// shard is enough to guarantee a single allocation per distinct name, while
/// sixteen workers rarely contend on the same one. Keys point into the pool
/// itself, so the table stores no strings of its own.
const NameTable = struct {
    const shard_count = 64;

    /// Keyed by the name's full 64-bit hash rather than by the string, which
    /// halves the table's own footprint. A hit is confirmed by comparing the
    /// pooled bytes, so a collision costs a duplicate entry, never a wrong name.
    const Shard = struct {
        mutex: sync.Mutex = .{},
        map: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    };

    shards: [shard_count]Shard = @splat(.{}),

    /// Page-backed on purpose: this table is large, short-lived, and freed in
    /// one go, so its pages should go back to the OS rather than sit in a
    /// general-purpose allocator's free lists for the rest of the session.
    const allocator = std.heap.page_allocator;

    fn intern(
        self: *NameTable,
        _: std.mem.Allocator,
        tree: *Tree,
        name: []const u8,
    ) Tree.Name {
        if (name.len > std.math.maxInt(u16)) return tree.internName(name);

        const hash = std.hash.Wyhash.hash(0, name);
        const shard = &self.shards[hash % shard_count];

        shard.mutex.lock();
        defer shard.mutex.unlock();

        if (shard.map.get(hash)) |off| {
            const stored = tree.names.base[off .. off + name.len];
            if (std.mem.eql(u8, stored, name)) return .{ .off = off, .len = @intCast(name.len) };
            // Collision: store a private copy rather than alias another name.
            return tree.internName(name);
        }
        const interned = tree.internName(name);
        shard.map.put(allocator, hash, interned.off) catch {};
        return interned;
    }

    fn deinit(self: *NameTable, _: std.mem.Allocator) void {
        for (&self.shards) |*shard| shard.map.deinit(allocator);
    }

    fn uniqueCount(self: *const NameTable) usize {
        var total: usize = 0;
        for (&self.shards) |*shard| total += shard.map.count();
        return total;
    }
};

/// Multiply-linked files already counted.
///
/// Keyed on device as well as inode: inode numbers are only unique within a
/// volume, so with `cross_mounts` enabled an inode-only key would collide
/// across volumes and silently zero an unrelated file.
///
/// Only files with a link count above one are ever inserted, which on a real
/// volume is a small minority, so one mutex costs nothing measurable.
const LinkSet = struct {
    const Key = struct { dev: i32, id: u64 };

    mutex: sync.Mutex = .{},
    seen_ids: std.AutoHashMapUnmanaged(Key, void) = .empty,

    fn seen(self: *LinkSet, allocator: std.mem.Allocator, key: Key) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const gop = self.seen_ids.getOrPut(allocator, key) catch return false;
        return gop.found_existing;
    }

    fn deinit(self: *LinkSet, allocator: std.mem.Allocator) void {
        self.seen_ids.deinit(allocator);
    }
};

pub const Scanner = struct {
    allocator: std.mem.Allocator,
    tree: *Tree,
    opts: Options,
    progress: Progress = .{},
    cancelled: std.atomic.Value(bool) = .init(false),

    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},
    queue: std.ArrayList(u32) = .empty,
    busy: usize = 0,
    threads: []std.Thread = &.{},
    links: LinkSet = .{},
    names: NameTable = .{},

    pub fn init(allocator: std.mem.Allocator, tree: *Tree, opts: Options) Scanner {
        return .{ .allocator = allocator, .tree = tree, .opts = opts };
    }

    pub fn deinit(self: *Scanner) void {
        self.names.deinit(self.allocator);
        self.links.deinit(self.allocator);
        self.queue.deinit(self.allocator);
        if (self.threads.len != 0) self.allocator.free(self.threads);
    }

    pub fn cancel(self: *Scanner) void {
        self.cancelled.store(true, .release);
        self.mutex.lock();
        self.queue.clearRetainingCapacity();
        self.mutex.unlock();
        self.cond.broadcast();
    }

    /// Seed the tree with `root_path` and start the worker threads.
    pub fn start(self: *Scanner, root_path: []const u8) !void {
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real = realPath(root_path, &real_buf) catch root_path;

        const tree = self.tree;
        tree.root_path = try tree.allocator.dupe(u8, real);

        var path_z: [std.fs.max_path_bytes]u8 = undefined;
        const real_z = try toSentinel(real, &path_z);
        var st: std.c.Stat = undefined;
        if (stat(real_z.ptr, &st) != 0) return error.RootUnreadable;
        tree.root_dev = @intCast(st.dev);

        const root_index = tree.nodes.allocRun(1) orelse return error.OutOfNodes;
        tree.root = root_index;

        const base = std.fs.path.basename(real);
        const interned = tree.internName(if (base.len == 0) real else base);
        tree.nodes.at(root_index).* = .{
            .logical = 0,
            .physical = 0,
            .children_off = 0,
            .children_len = 0,
            .parent = none,
            .name_off = interned.off,
            .name_len = interned.len,
            .ext_id = 0,
            .kind = .dir,
            .flags = .{},
            .depth = 0,
            .file_count = 0,
            .dir_count = 1,
        };

        try self.queue.append(self.allocator, root_index);

        const cpus = self.opts.threads orelse std.Thread.getCpuCount() catch 4;
        const n = std.math.clamp(cpus, 1, 16);
        self.threads = try self.allocator.alloc(std.Thread, n);
        var spawned: usize = 0;
        errdefer {
            self.cancel();
            for (self.threads[0..spawned]) |t| t.join();
        }
        while (spawned < n) : (spawned += 1) {
            self.threads[spawned] = try std.Thread.spawn(.{}, worker, .{self});
        }
    }

    /// Join the workers, then build the derived indexes.
    pub fn finish(self: *Scanner) void {
        for (self.threads) |t| t.join();
        self.allocator.free(self.threads);
        self.threads = &.{};

        self.tree.sortChildren(.{ .size = .physical }, false);
        // Only needed while walking; the pool it points into stays.
        self.names.deinit(self.allocator);
        self.names = .{};
        self.progress.finished.store(true, .release);
    }

    fn pop(self: *Scanner) ?u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (self.cancelled.load(.acquire)) return null;
            if (self.queue.pop()) |job| {
                self.busy += 1;
                return job;
            }
            if (self.busy == 0) return null;
            self.cond.wait(&self.mutex);
        }
    }

    fn complete(self: *Scanner) void {
        self.mutex.lock();
        self.busy -= 1;
        const drained = self.busy == 0 and self.queue.items.len == 0;
        self.mutex.unlock();
        if (drained) self.cond.broadcast();
    }

    fn isExcluded(self: *const Scanner, name: []const u8) bool {
        for (self.opts.exclude) |pattern| {
            if (std.mem.eql(u8, name, pattern)) return true;
        }
        return false;
    }

    fn push(self: *Scanner, children: []const u32) void {
        if (children.len == 0) return;
        self.mutex.lock();
        self.queue.appendSlice(self.allocator, children) catch {};
        self.mutex.unlock();
        self.cond.broadcast();
    }
};

const Pending = struct {
    name_off: u32,
    name_len: u16,
    kind: Kind,
    flags: Flags,
    logical: u64,
    physical: u64,
};

fn worker(self: *Scanner) void {
    const attr_buf = self.allocator.alignedAlloc(u8, .of(u64), 256 * 1024) catch return;
    defer self.allocator.free(attr_buf);

    var entries: std.ArrayList(Pending) = .empty;
    defer entries.deinit(self.allocator);
    var subdirs: std.ArrayList(u32) = .empty;
    defer subdirs.deinit(self.allocator);
    const path_buf = self.allocator.alloc(u8, std.fs.max_path_bytes) catch return;
    defer self.allocator.free(path_buf);

    while (self.pop()) |job| {
        scanDirectory(self, job, attr_buf, path_buf, &entries, &subdirs) catch {};
        self.complete();
    }
    // Wake any thread still parked on the condition so it can observe the
    // drained queue and exit too.
    self.cond.broadcast();
}

fn scanDirectory(
    self: *Scanner,
    index: u32,
    attr_buf: []align(8) u8,
    path_buf: []u8,
    entries: *std.ArrayList(Pending),
    subdirs: *std.ArrayList(u32),
) !void {
    const tree = self.tree;
    const path = tree.pathOf(index, path_buf) catch {
        tree.get(index).flags.unreadable = true;
        return;
    };

    var path_z_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = toSentinel(path, &path_z_buf) catch return;

    const fd = std.c.open(path_z.ptr, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    });
    if (fd < 0) {
        tree.get(index).flags.unreadable = true;
        _ = self.progress.unreadable.fetchAdd(1, .monotonic);
        return;
    }
    defer _ = std.c.close(fd);

    // One fstat per directory, needed for the mount check and to key hard
    // links by volume. Negligible next to the bulk calls below.
    var dir_stat: std.c.Stat = undefined;
    if (std.c.fstat(fd, &dir_stat) != 0) return;
    const dev: i32 = @intCast(dir_stat.dev);
    if (!self.opts.cross_mounts and index != tree.root and dev != tree.root_dev) {
        tree.get(index).flags.mount_point = true;
        return;
    }

    entries.clearRetainingCapacity();

    var alist = AttrList{
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID,
        .fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE,
    };

    const depth = tree.get(index).depth;
    const inside_bundle = tree.get(index).flags.bundle or tree.get(index).flags.in_bundle;
    while (true) {
        if (self.cancelled.load(.acquire)) return;
        const n = getattrlistbulk(fd, &alist, attr_buf.ptr, attr_buf.len, 0);
        if (n <= 0) break; // 0 = end of directory, <0 = error; treat both as done

        var cursor: usize = 0;
        var remaining: usize = @intCast(n);
        while (remaining > 0) : (remaining -= 1) {
            const entry = attr_buf[cursor..];
            if (entry.len < min_entry_len) break;
            const entry_len = readU32(entry, off_length);
            if (entry_len < min_entry_len or entry_len > entry.len) break;
            cursor += entry_len;
            const record = entry[0..entry_len];

            const returned_commonattr = readU32(record, off_returned_commonattr);
            const returned_fileattr = readU32(record, off_returned_fileattr);
            const name_offset = readI32(record, off_name_ref);
            const name_length = readU32(record, off_name_ref + 4);
            const objtype = readU32(record, off_objtype);

            // Attributes are emitted only when they apply, in ascending bit
            // order, so walk the returned bitmaps rather than indexing a
            // layout: a directory carries no ATTR_FILE_* at all.
            var tail: usize = off_variable;
            var file_id: u64 = 0;
            var link_count: u32 = 1;
            var logical: u64 = 0;
            var physical: u64 = 0;
            if (returned_commonattr & ATTR_CMN_FILEID != 0) {
                if (tail + 8 > record.len) continue;
                file_id = readU64(record, tail);
                tail += 8;
            }
            if (returned_fileattr & ATTR_FILE_LINKCOUNT != 0) {
                if (tail + 4 > record.len) continue;
                link_count = readU32(record, tail);
                tail += 4;
            }
            if (returned_fileattr & ATTR_FILE_TOTALSIZE != 0) {
                if (tail + 8 > record.len) continue;
                logical = readU64(record, tail);
                tail += 8;
            }
            if (returned_fileattr & ATTR_FILE_ALLOCSIZE != 0) {
                if (tail + 8 > record.len) continue;
                physical = readU64(record, tail);
                tail += 8;
            }

            // A hard-linked file occupies its blocks once, however many names
            // point at it. Count the first name we reach and zero the rest, so
            // totals answer "space recovered if this went away", as du does.
            var duplicate = false;
            if (link_count > 1 and kindOf(objtype) == .file) {
                duplicate = self.links.seen(self.allocator, .{ .dev = dev, .id = file_id });
            }

            const name_start = @as(isize, off_name_ref) + name_offset;
            if (name_start < 0 or name_length == 0) continue;
            const start: usize = @intCast(name_start);
            if (start + name_length > record.len) continue;
            // The name is NUL-terminated and `name_length` counts the terminator.
            const raw = record[start .. start + name_length - 1];
            if (raw.len == 0 or std.mem.eql(u8, raw, ".") or std.mem.eql(u8, raw, "..")) continue;
            if (self.isExcluded(raw)) continue;

            const interned = self.names.intern(self.allocator, tree, raw);
            const kind = kindOf(objtype);
            try entries.append(self.allocator, .{
                .name_off = interned.off,
                .name_len = interned.len,
                .kind = kind,
                .flags = .{
                    .bundle = kind == .dir and isBundleName(raw),
                    .in_bundle = inside_bundle,
                    .hard_link_copy = duplicate,
                },
                .logical = if (kind == .dir or duplicate) 0 else logical,
                .physical = if (kind == .dir or duplicate) 0 else physical,
            });
        }
    }

    if (entries.items.len == 0) {
        _ = self.progress.dirs.fetchAdd(1, .monotonic);
        return;
    }

    const run = tree.nodes.allocRun(entries.items.len) orelse return error.OutOfNodes;

    subdirs.clearRetainingCapacity();
    var delta = Tree.Delta{};
    for (entries.items, 0..) |e, i| {
        const child_index = run + @as(u32, @intCast(i));
        tree.nodes.at(child_index).* = .{
            .logical = e.logical,
            .physical = e.physical,
            .children_off = 0,
            .children_len = 0,
            .parent = index,
            .name_off = e.name_off,
            .name_len = e.name_len,
            .ext_id = 0,
            .kind = e.kind,
            .flags = e.flags,
            .depth = depth +| 1,
            .file_count = if (e.kind == .dir) 0 else 1,
            .dir_count = if (e.kind == .dir) 1 else 0,
        };
        if (e.kind == .dir) {
            delta.dirs += 1;
            try subdirs.append(self.allocator, child_index);
        } else {
            delta.files += 1;
            delta.logical += e.logical;
            delta.physical += e.physical;
        }
    }

    // Publish the run only once every child is written, then fold its totals
    // into this directory and everything above it.
    tree.publishChildren(index, run, @intCast(entries.items.len));
    tree.propagate(index, delta);

    _ = self.progress.dirs.fetchAdd(1, .monotonic);
    _ = self.progress.files.fetchAdd(delta.files, .monotonic);
    _ = self.progress.bytes.fetchAdd(delta.logical, .monotonic);

    self.push(subdirs.items);
}

/// Copy `path` into `buf` with a NUL terminator, for the libc calls below.
fn toSentinel(path: []const u8, buf: *[std.fs.max_path_bytes]u8) ![:0]const u8 {
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

fn realPath(path: []const u8, out: *[std.fs.max_path_bytes]u8) ![]const u8 {
    var in: [std.fs.max_path_bytes]u8 = undefined;
    const in_z = try toSentinel(path, &in);
    const resolved = std.c.realpath(in_z.ptr, out) orelse return error.RealPathFailed;
    return std.mem.span(resolved);
}

// Entries are packed, so every multi-byte field may be unaligned.
fn kindOf(objtype: u32) Kind {
    return switch (objtype) {
        VDIR => .dir,
        VREG => .file,
        VLNK => .symlink,
        else => .other,
    };
}

fn readU32(buf: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, buf[offset..][0..4], .little);
}

fn readI32(buf: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, buf[offset..][0..4], .little);
}

fn readU64(buf: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, buf[offset..][0..8], .little);
}

// ---------------------------------------------------------------------------

test "bundle detection" {
    try std.testing.expect(isBundleName("Safari.app"));
    try std.testing.expect(isBundleName("Photos Library.photoslibrary"));
    try std.testing.expect(isBundleName("MyProj.xcodeproj"));
    try std.testing.expect(!isBundleName("notes.txt"));
    try std.testing.expect(!isBundleName("app"));
    try std.testing.expect(!isBundleName(".app"));
}

test "scan reports the same totals as the filesystem" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A shape with nesting, an empty directory, and known byte counts.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = &[_]u8{'x'} ** 1000 });
    try tmp.dir.createDirPath(io, "sub/deeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.bin", .data = &[_]u8{'y'} ** 2500 });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/deeper/c.dat", .data = &[_]u8{'z'} ** 77 });
    try tmp.dir.createDirPath(io, "empty");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try testTmpPath(&tmp, &root_buf);

    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();

    var scanner = Scanner.init(std.testing.allocator, &tree, .{ .threads = 4 });
    defer scanner.deinit();
    try scanner.start(root);
    scanner.finish();

    const r = tree.get(tree.root);
    try std.testing.expectEqual(@as(u64, 1000 + 2500 + 77), r.logical);
    try std.testing.expectEqual(@as(u32, 3), r.file_count);
    // root + sub + deeper + empty
    try std.testing.expectEqual(@as(u32, 4), r.dir_count);
    // Physical is allocation-block rounded, so it must exceed logical here.
    try std.testing.expect(r.physical >= r.logical);
}

test "scan sorts children largest first" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "small", .data = &[_]u8{'x'} ** 10 });
    try tmp.dir.writeFile(io, .{ .sub_path = "big", .data = &[_]u8{'x'} ** 9000 });
    try tmp.dir.writeFile(io, .{ .sub_path = "mid", .data = &[_]u8{'x'} ** 500 });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try testTmpPath(&tmp, &root_buf);

    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();
    var scanner = Scanner.init(std.testing.allocator, &tree, .{ .threads = 2 });
    defer scanner.deinit();
    try scanner.start(root);
    scanner.finish();

    try std.testing.expectEqual(@as(u32, 3), tree.childCount(tree.root));
    try std.testing.expectEqualStrings("big", tree.name(tree.sortedChild(tree.root, 0)));
    try std.testing.expectEqualStrings("mid", tree.name(tree.sortedChild(tree.root, 1)));
    try std.testing.expectEqualStrings("small", tree.name(tree.sortedChild(tree.root, 2)));
}

test "pathOf round-trips through a real scan" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "one/two");
    try tmp.dir.writeFile(io, .{ .sub_path = "one/two/three.txt", .data = "hello" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try testTmpPath(&tmp, &root_buf);

    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();
    var scanner = Scanner.init(std.testing.allocator, &tree, .{ .threads = 1 });
    defer scanner.deinit();
    try scanner.start(root);
    scanner.finish();

    const one = tree.sortedChild(tree.root, 0);
    const two = tree.sortedChild(one, 0);
    const three = tree.sortedChild(two, 0);
    try std.testing.expectEqualStrings("three.txt", tree.name(three));
    try std.testing.expectEqual(@as(u64, 5), tree.get(three).logical);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = try tree.pathOf(three, &buf);
    var p_z: [std.fs.max_path_bytes]u8 = undefined;
    const p_zs = try toSentinel(p, &p_z);
    var st: std.c.Stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), stat(p_zs.ptr, &st));
    try std.testing.expectEqual(@as(u64, 5), @as(u64, @intCast(st.size)));
}

/// Absolute path of a testing tmp dir; `Io.Dir` has no realpath.
pub fn testTmpPath(tmp: *std.testing.TmpDir, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    return realPath(rel, buf);
}

test "hard links are counted once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "original", .data = &[_]u8{'x'} ** 4000 });
    try tmp.dir.createDirPath(io, "elsewhere");

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try testTmpPath(&tmp, &root_buf);

    // Three names, one inode: the total must reflect one file's worth of disk.
    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    var b_buf: [std.fs.max_path_bytes]u8 = undefined;
    var c_buf: [std.fs.max_path_bytes]u8 = undefined;
    const original = try std.fmt.bufPrintZ(&a_buf, "{s}/original", .{root});
    const link_one = try std.fmt.bufPrintZ(&b_buf, "{s}/hardlink", .{root});
    const link_two = try std.fmt.bufPrintZ(&c_buf, "{s}/elsewhere/hardlink", .{root});
    try std.testing.expectEqual(@as(c_int, 0), link(original.ptr, link_one.ptr));
    try std.testing.expectEqual(@as(c_int, 0), link(original.ptr, link_two.ptr));

    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();
    var scanner = Scanner.init(std.testing.allocator, &tree, .{ .threads = 1 });
    defer scanner.deinit();
    try scanner.start(root);
    scanner.finish();

    const r = tree.get(tree.root);
    try std.testing.expectEqual(@as(u64, 4000), r.logical);
    // All three names still appear; only their sizes are suppressed.
    try std.testing.expectEqual(@as(u32, 3), r.file_count);
}

extern "c" fn link(existing: [*:0]const u8, new_path: [*:0]const u8) c_int;

test "excluded names are skipped" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.bin", .data = &[_]u8{0} ** 3000 });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.bin", .data = &[_]u8{0} ** 5000 });
    try tmp.dir.createDirPath(io, "Private");
    try tmp.dir.writeFile(io, .{ .sub_path = "Private/notes.txt", .data = &[_]u8{0} ** 9000 });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try testTmpPath(&tmp, &root_buf);

    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();
    var scanner = Scanner.init(std.testing.allocator, &tree, .{
        .threads = 1,
        .exclude = &.{ "secret.bin", "Private" },
    });
    defer scanner.deinit();
    try scanner.start(root);
    scanner.finish();

    // Only the kept file remains, and the excluded subtree contributes nothing.
    try std.testing.expectEqual(@as(u32, 1), tree.childCount(tree.root));
    try std.testing.expectEqualStrings("keep.bin", tree.name(tree.sortedChild(tree.root, 0)));
    try std.testing.expectEqual(@as(u64, 3000), tree.get(tree.root).logical);
}
