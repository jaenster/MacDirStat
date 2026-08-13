//! AppKit front end.
//!
//! Three panes, as in WinDirStat: a directory outline, an extension list, and
//! the treemap. The outline and extension list are real AppKit controls; the
//! treemap is an `NSView` subclass that blits the RGBA buffer `treemap.zig`
//! produces.
//!
//! There is exactly one window, so the Objective-C method implementations reach
//! their state through a single `state` global rather than through per-instance
//! ivars. That keeps every trampoline a plain C function.

const std = @import("std");
const objc = @import("objc.zig");
const model = @import("model.zig");
const scan = @import("scan.zig");
const extensions = @import("extensions.zig");
const treemap = @import("treemap.zig");
const format = @import("format.zig");
const clock = @import("clock.zig");
const demo = @import("demo.zig");

const Id = objc.Id;
const Sel = objc.Sel;
const NSInteger = objc.NSInteger;
const NSUInteger = objc.NSUInteger;
const CGRect = objc.CGRect;
const CGPoint = objc.CGPoint;
const CGSize = objc.CGSize;
const msg = objc.msgSend;

// AppKit constants we need by value.
const style_titled: NSUInteger = 1 << 0;
const style_closable: NSUInteger = 1 << 1;
const style_miniaturizable: NSUInteger = 1 << 2;
const style_resizable: NSUInteger = 1 << 3;
const backing_buffered: NSUInteger = 2;
const activation_policy_regular: NSInteger = 0;
const view_width_sizable: NSUInteger = 2;
const view_height_sizable: NSUInteger = 16;
const view_min_x_margin: NSUInteger = 1;
const view_max_y_margin: NSUInteger = 32;
const view_min_y_margin: NSUInteger = 8;
const modal_response_ok: NSInteger = 1;
const tracking_mouse_entered_exited: NSUInteger = 0x01;
const tracking_mouse_moved: NSUInteger = 0x02;
const tracking_active_in_key_window: NSUInteger = 0x20;
const tracking_in_visible_rect: NSUInteger = 0x200;
const text_alignment_left: NSInteger = 0;
const text_alignment_center: NSInteger = 1;
const text_alignment_right: NSInteger = 2;
const line_break_by_truncating_middle: NSUInteger = 5;
const split_view_divider_thin: NSInteger = 2;
const row_size_style_small: NSInteger = 1;
/// NSTableViewFirstColumnOnlyAutoresizingStyle: spare width grows the first
/// column instead of pushing the trailing ones out of view.
const column_autoresizing_first_only: NSUInteger = 5;
const level_indicator_continuous_capacity: NSUInteger = 1;
const progress_style_spinning: NSUInteger = 1;
const control_size_mini: NSUInteger = 2;
const bitmap_file_type_png: NSUInteger = 4;
/// NSAlertFirstButtonReturn.
const alert_first_button: NSInteger = 1000;

/// Window layout. Collected here because these are the numbers most likely to
/// be adjusted, and hunting them through the construction code is tedious.
const layout = struct {
    const default_width: f64 = 1180;
    const default_height: f64 = 820;
    const min_width: f64 = 760;
    const min_height: f64 = 520;
    const status_height: f64 = 24;
    /// Left margin of the status text when idle, and when the spinner shows.
    const status_inset: f64 = 9;
    const status_busy_inset: f64 = 28;
    /// Widths of the two right-hand status panes, as WinDirStat divides them.
    /// Sized so the longest realistic reading ("On Disk: Σ 1.44 TiB",
    /// "Memory: 486 MiB") fits with room to spare — a clipped unit turns a
    /// number into a lie.
    const status_size_pane: f64 = 230;
    const status_memory_pane: f64 = 150;
    /// Height of the upper pane (outline + extensions) as a fraction.
    const top_fraction: f64 = 0.5;
    /// Width of the outline within the upper pane, as a fraction.
    const outline_fraction: f64 = 0.72;
    const spinner_rect = CGRect{ .origin = .{ .x = 7, .y = 4 }, .size = .{ .width = 16, .height = 16 } };
    const indent_per_level: f64 = 14;
    const min_column_width: f64 = 40;
    const placeholder_font_size: f64 = 14;
    const placeholder_box_height: f64 = 68;
};

/// Timings, in seconds.
const timing = struct {
    /// How often the scan is polled from the main thread.
    const tick: f64 = 0.1;
    /// Redraw the growing tree every Nth tick. Every tick would spend more time
    /// laying out the map than the walk spends reading the disk.
    const redraw_every_ticks: u32 = 3;
    /// Delay before offering the folder chooser, so the window is up first.
    const chooser_delay: f64 = 0.25;
    /// Run-loop turns to allow for layout before a snapshot is taken.
    const snapshot_settle: f64 = 0.6;
};

// ---------------------------------------------------------------------------
// CoreGraphics
// ---------------------------------------------------------------------------

const CGContextRef = ?*anyopaque;
const CGImageRef = ?*anyopaque;
const CGColorSpaceRef = ?*anyopaque;
const CGDataProviderRef = ?*anyopaque;

extern "c" fn CGColorSpaceCreateDeviceRGB() CGColorSpaceRef;
extern "c" fn CGColorSpaceRelease(space: CGColorSpaceRef) void;
extern "c" fn CGDataProviderCreateWithData(
    info: ?*anyopaque,
    data: ?*const anyopaque,
    size: usize,
    release: ?*const anyopaque,
) CGDataProviderRef;
extern "c" fn CGDataProviderRelease(provider: CGDataProviderRef) void;
extern "c" fn CGImageCreate(
    width: usize,
    height: usize,
    bits_per_component: usize,
    bits_per_pixel: usize,
    bytes_per_row: usize,
    space: CGColorSpaceRef,
    bitmap_info: u32,
    provider: CGDataProviderRef,
    decode: ?*const f64,
    should_interpolate: bool,
    intent: i32,
) CGImageRef;
extern "c" fn CGImageRelease(image: CGImageRef) void;
extern "c" fn CGContextDrawImage(ctx: CGContextRef, rect: CGRect, image: CGImageRef) void;
extern "c" fn CGContextSaveGState(ctx: CGContextRef) void;
extern "c" fn CGContextRestoreGState(ctx: CGContextRef) void;
extern "c" fn CGContextTranslateCTM(ctx: CGContextRef, tx: f64, ty: f64) void;
extern "c" fn CGContextScaleCTM(ctx: CGContextRef, sx: f64, sy: f64) void;
extern "c" fn CGContextSetRGBStrokeColor(ctx: CGContextRef, r: f64, g: f64, b: f64, a: f64) void;
extern "c" fn CGContextSetLineWidth(ctx: CGContextRef, w: f64) void;
extern "c" fn CGContextStrokeRect(ctx: CGContextRef, rect: CGRect) void;
extern "c" fn CGContextSetInterpolationQuality(ctx: CGContextRef, q: i32) void;
extern "c" fn CGContextSetRGBFillColor(ctx: CGContextRef, r: f64, g: f64, b: f64, a: f64) void;
extern "c" fn CGContextFillRect(ctx: CGContextRef, rect: CGRect) void;

/// kCGImageAlphaNoneSkipLast: our buffer carries no meaningful alpha.
const alpha_none_skip_last: u32 = 5;
const interpolation_none: i32 = 1;

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

const Phase = enum { idle, scanning, ready };

const State = struct {
    gpa: std.mem.Allocator,

    tree: ?model.Tree = null,
    table: ?extensions.Table = null,
    canvas: ?treemap.Canvas = null,
    scanner: ?*scan.Scanner = null,
    watcher: ?std.Thread = null,
    scan_done: std.atomic.Value(bool) = .init(false),
    phase: Phase = .idle,
    scan_started_ns: u64 = 0,
    scan_ms: f64 = 0,
    ticks: u32 = 0,

    /// Node the outline view and treemap agree is current.
    selected: u32 = model.none,
    /// Node under the pointer, for the status readout.
    hovered: u32 = model.none,
    /// Subtree the treemap is showing; equal to the tree root unless zoomed.
    map_root: u32 = model.none,

    bundles_opaque: bool = true,
    metric: model.Metric = .physical,
    sort_key: model.SortKey = .{ .size = .physical },
    sort_ascending: bool = false,

    window: Id = null,
    outline: Id = null,
    ext_table: Id = null,
    map_view: Id = null,
    status: Id = null,
    status_size: Id = null,
    status_memory: Id = null,
    spinner: Id = null,
    delegate: Id = null,

    context_menu: Id = null,
    map_image: CGImageRef = null,
    map_dirty: bool = true,

    /// When set, the window is captured to this path once the first scan
    /// finishes and the app then quits. Lets the UI be inspected headlessly:
    /// a process may always render its own views, with no screen-recording
    /// permission involved.
    snapshot_path: ?[]const u8 = null,
    /// When set, capture this many seconds after launch instead of waiting for
    /// the scan to finish, so the in-progress state can be inspected too.
    snapshot_delay: f64 = 0,
    /// Entry names the scan skips; see `scan.Options.exclude`.
    exclude: []const []const u8 = &.{},

    fn hasTree(self: *const State) bool {
        return self.tree != null and self.tree.?.root != model.none;
    }

    fn treePtr(self: *State) *model.Tree {
        return &self.tree.?;
    }
};

var state: State = undefined;

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

pub fn run(
    gpa: std.mem.Allocator,
    initial_path: ?[]const u8,
    snapshot_path: ?[]const u8,
    snapshot_delay: f64,
    use_demo: bool,
    exclude: []const []const u8,
) !void {
    state = .{
        .gpa = gpa,
        .snapshot_path = snapshot_path,
        .snapshot_delay = snapshot_delay,
        .exclude = exclude,
    };

    const pool = objc.AutoreleasePool.begin();
    defer pool.end();

    registerClasses();

    const app = msg(Id, objc.getClass("NSApplication"), "sharedApplication", .{});
    _ = msg(bool, app, "setActivationPolicy:", .{activation_policy_regular});

    state.delegate = msg(Id, msg(Id, delegate_class, "alloc", .{}), "init", .{});
    msg(void, app, "setDelegate:", .{state.delegate});

    installMenuBar(app);
    state.context_menu = objc.retain(buildContextMenu());
    buildWindow();

    // Poll the scan from the main thread; the workers never touch AppKit.
    const timer = msg(
        Id,
        objc.getClass("NSTimer"),
        "scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:",
        .{
            timing.tick,
            state.delegate,
            objc.sel("tick:"),
            @as(Id, null),
            true,
        },
    );
    _ = timer;

    if (state.snapshot_path != null and state.snapshot_delay > 0) scheduleSnapshot(state.snapshot_delay);

    if (use_demo) {
        startDemo();
    } else if (initial_path) |path| {
        startScan(path);
    } else if (state.snapshot_path != null) {
        // Nothing to scan, so capture the empty state instead.
        scheduleSnapshot(timing.snapshot_settle);
    } else {
        // The app does nothing until something is chosen, so ask once the
        // window is on screen rather than presenting an empty grid.
        _ = msg(
            Id,
            objc.getClass("NSTimer"),
            "scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:",
            .{ timing.chooser_delay, state.delegate, objc.sel("openFolder:"), @as(Id, null), false },
        );
    }

    msg(void, app, "activateIgnoringOtherApps:", .{true});
    msg(void, app, "run", .{});
}

// ---------------------------------------------------------------------------
// Class registration
// ---------------------------------------------------------------------------

var delegate_class: objc.Class = null;
var map_view_class: objc.Class = null;

fn registerClasses() void {
    const d = objc.ClassBuilder.init("MDSDelegate", "NSObject");
    d.addMethod("applicationShouldTerminateAfterLastWindowClosed:", "B@:@", terminateAfterLastWindow);
    d.addMethod("tick:", "v@:@", onTick);
    d.addMethod("openFolder:", "v@:@", onOpenFolder);
    d.addMethod("scanHome:", "v@:@", onScanHome);
    d.addMethod("rescan:", "v@:@", onRescan);
    d.addMethod("toggleBundles:", "v@:@", onToggleBundles);
    d.addMethod("toggleMetric:", "v@:@", onToggleMetric);
    d.addMethod("revealInFinder:", "v@:@", onRevealInFinder);
    d.addMethod("moveToTrash:", "v@:@", onMoveToTrash);
    d.addMethod("copyPath:", "v@:@", onCopyPath);
    d.addMethod("zoomIntoSelection:", "v@:@", onZoomIn);
    d.addMethod("zoomOut:", "v@:@", onZoomOut);
    d.addMethod("captureSnapshot:", "v@:@", onCaptureSnapshot);
    // Outline view data source and delegate.
    d.addMethod("outlineView:numberOfChildrenOfItem:", "q@:@@", outlineNumberOfChildren);
    d.addMethod("outlineView:child:ofItem:", "@@:@q@", outlineChild);
    d.addMethod("outlineView:isItemExpandable:", "B@:@@", outlineIsExpandable);
    d.addMethod("outlineView:objectValueForTableColumn:byItem:", "@@:@@@", outlineObjectValue);
    d.addMethod("outlineViewSelectionDidChange:", "v@:@", outlineSelectionChanged);
    d.addMethod("outlineView:didClickTableColumn:", "v@:@@", outlineDidClickColumn);
    // Extension table data source.
    d.addMethod("numberOfRowsInTableView:", "q@:@", tableRowCount);
    d.addMethod("tableView:objectValueForTableColumn:row:", "@@:@@q", tableObjectValue);
    delegate_class = d.register();

    const v = objc.ClassBuilder.init("MDSTreemapView", "NSView");
    v.addMethod("drawRect:", "v@:{CGRect={CGPoint=dd}{CGSize=dd}}", mapDrawRect);
    v.addMethod("isFlipped", "B@:", mapIsFlipped);
    v.addMethod("mouseDown:", "v@:@", mapMouseDown);
    v.addMethod("mouseMoved:", "v@:@", mapMouseMoved);
    v.addMethod("mouseExited:", "v@:@", mapMouseExited);
    v.addMethod("acceptsFirstResponder", "B@:", mapAcceptsFirstResponder);
    v.addMethod("menuForEvent:", "@@:@", mapMenuForEvent);
    map_view_class = v.register();
}

// ---------------------------------------------------------------------------
// Window construction
// ---------------------------------------------------------------------------

fn buildWindow() void {
    const win = msg(Id, objc.alloc("NSWindow"), "initWithContentRect:styleMask:backing:defer:", .{
        CGRect.make(0, 0, layout.default_width, layout.default_height),
        style_titled | style_closable | style_miniaturizable | style_resizable,
        backing_buffered,
        false,
    });
    msg(void, win, "setTitle:", .{objc.str("MacDirStat")});
    msg(void, win, "setMinSize:", .{CGSize{ .width = layout.min_width, .height = layout.min_height }});
    msg(void, win, "center", .{});
    state.window = win;

    const content = msg(Id, win, "contentView", .{});
    const bounds = msg(CGRect, content, "bounds", .{});

    // Status line pinned to the bottom.
    // Three panes, as WinDirStat divides its status bar: state on the left,
    // then the total, then the program's own memory use.
    const panes = bounds.size.width - layout.status_size_pane - layout.status_memory_pane;
    const status_frame = CGRect.make(
        layout.status_inset,
        0,
        panes - layout.status_inset,
        layout.status_height,
    );
    const spinner = msg(Id, objc.alloc("NSProgressIndicator"), "initWithFrame:", .{
        layout.spinner_rect,
    });
    // Total work is unknowable until the walk finishes, so an indeterminate
    // spinner is the honest indicator; the live counts carry the detail.
    msg(void, spinner, "setStyle:", .{progress_style_spinning});
    msg(void, spinner, "setIndeterminate:", .{true});
    msg(void, spinner, "setControlSize:", .{control_size_mini});
    msg(void, spinner, "setDisplayedWhenStopped:", .{false});
    msg(void, spinner, "setAutoresizingMask:", .{view_max_y_margin});
    const status = msg(Id, objc.alloc("NSTextField"), "initWithFrame:", .{status_frame});
    msg(void, status, "setEditable:", .{false});
    msg(void, status, "setBordered:", .{false});
    msg(void, status, "setDrawsBackground:", .{true});
    msg(void, status, "setBackgroundColor:", .{
        msg(Id, objc.getClass("NSColor"), "controlBackgroundColor", .{}),
    });
    msg(void, status, "setSelectable:", .{false});
    msg(void, status, "setAlignment:", .{text_alignment_left});
    msg(void, status, "setAutoresizingMask:", .{view_width_sizable | view_max_y_margin});
    msg(void, content, "addSubview:", .{status});
    msg(void, content, "addSubview:", .{spinner});
    state.status = status;
    state.spinner = spinner;

    state.status_size = addStatusPane(content, CGRect.make(
        panes,
        0,
        layout.status_size_pane,
        layout.status_height,
    ));
    state.status_memory = addStatusPane(content, CGRect.make(
        panes + layout.status_size_pane,
        0,
        layout.status_memory_pane,
        layout.status_height,
    ));
    setStatus("Ready");
    refreshStatusPanes();

    // Everything else fills the space above it.
    const split_frame = CGRect.make(
        0,
        layout.status_height,
        bounds.size.width,
        bounds.size.height - layout.status_height,
    );
    const outer = msg(Id, objc.alloc("NSSplitView"), "initWithFrame:", .{split_frame});
    msg(void, outer, "setVertical:", .{false});
    msg(void, outer, "setDividerStyle:", .{split_view_divider_thin});
    msg(void, outer, "setAutoresizingMask:", .{view_width_sizable | view_height_sizable});
    msg(void, content, "addSubview:", .{outer});

    const top_height = split_frame.size.height * layout.top_fraction;
    const inner = msg(Id, objc.alloc("NSSplitView"), "initWithFrame:", .{
        CGRect.make(0, 0, split_frame.size.width, top_height),
    });
    msg(void, inner, "setVertical:", .{true});
    msg(void, inner, "setDividerStyle:", .{split_view_divider_thin});

    const tree_width = split_frame.size.width * layout.outline_fraction;
    msg(void, inner, "addSubview:", .{buildOutline(CGRect.make(0, 0, tree_width, top_height))});
    msg(void, inner, "addSubview:", .{buildExtensionList(CGRect.make(
        0,
        0,
        split_frame.size.width - tree_width,
        top_height,
    ))});
    msg(void, outer, "addSubview:", .{inner});

    const map = msg(Id, msg(Id, map_view_class, "alloc", .{}), "initWithFrame:", .{
        CGRect.make(0, 0, split_frame.size.width, split_frame.size.height - top_height),
    });
    installTracking(map);
    msg(void, map, "setMenu:", .{state.context_menu});
    msg(void, outer, "addSubview:", .{map});
    state.map_view = map;

    msg(void, win, "makeKeyAndOrderFront:", .{@as(Id, null)});
}

/// A right-hand status pane: same background as the main one, with a hairline
/// separating it.
fn addStatusPane(content: Id, frame: CGRect) Id {
    const box = msg(Id, objc.alloc("NSBox"), "initWithFrame:", .{frame});
    msg(void, box, "setBoxType:", .{@as(NSUInteger, 4)}); // NSBoxCustom
    msg(void, box, "setBorderType:", .{@as(NSUInteger, 0)}); // NSNoBorder
    msg(void, box, "setTitlePosition:", .{@as(NSUInteger, 0)}); // NSNoTitle
    msg(void, box, "setFillColor:", .{
        msg(Id, objc.getClass("NSColor"), "controlBackgroundColor", .{}),
    });
    msg(void, box, "setAutoresizingMask:", .{view_min_x_margin | view_max_y_margin});

    const label = msg(Id, objc.alloc("NSTextField"), "initWithFrame:", .{
        CGRect.make(10, 3, frame.size.width - 16, layout.status_height - 6),
    });
    msg(void, label, "setEditable:", .{false});
    msg(void, label, "setBordered:", .{false});
    msg(void, label, "setDrawsBackground:", .{false});
    msg(void, label, "setSelectable:", .{false});
    msg(void, label, "setStringValue:", .{objc.str("")});
    msg(void, box, "addSubview:", .{label});
    msg(void, content, "addSubview:", .{box});
    return label;
}

fn setPane(field: Id, text: []const u8) void {
    if (field == null) return;
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrintZ(&buf, "{s}", .{text}) catch return;
    msg(void, field, "setStringValue:", .{objc.str(line)});
}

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

/// Current resident size.
///
/// Deliberately not `getrusage`'s `ru_maxrss`, which is the high-water mark and
/// never falls: after a large scan it would keep reporting the peak long after
/// the memory went back, which is exactly the misleading number a memory
/// readout should not show.
fn residentBytes() u64 {
    const mach_task_basic_info: u32 = 20;
    var info: MachTaskBasicInfo = undefined;
    var count: u32 = @sizeOf(MachTaskBasicInfo) / @sizeOf(u32);
    if (task_info(mach_task_self(), mach_task_basic_info, &info, &count) != 0) return 0;
    return info.resident_size;
}

fn refreshStatusPanes() void {
    var buf: [128]u8 = undefined;
    var size_buf: [32]u8 = undefined;

    if (state.hasTree()) {
        const totals = state.treePtr().totalsOf(state.tree.?.root);
        const shown = switch (state.metric) {
            .physical => totals.physical,
            .logical => totals.logical,
        };
        const label = if (state.metric == .physical) "On Disk" else "Logical";
        setPane(state.status_size, std.fmt.bufPrint(&buf, "{s}: \u{03a3} {s}", .{
            label, format.bytes(shown, &size_buf),
        }) catch "");
    } else {
        setPane(state.status_size, "On Disk: \u{03a3} 0 B");
    }

    setPane(state.status_memory, std.fmt.bufPrint(&buf, "Memory: {s}", .{
        format.bytes(residentBytes(), &size_buf),
    }) catch "");
}

/// Right-click menu, shared by the outline and the map.
fn buildContextMenu() Id {
    const menu = msg(Id, objc.alloc("NSMenu"), "initWithTitle:", .{objc.str("Item")});
    addTargetedItem(menu, "Reveal in Finder", "revealInFinder:", "");
    addTargetedItem(menu, "Copy Path", "copyPath:", "");
    addSeparator(menu);
    addTargetedItem(menu, "Zoom Into This", "zoomIntoSelection:", "");
    addSeparator(menu);
    addTargetedItem(menu, "Move to Trash", "moveToTrash:", "");
    return menu;
}

/// Right-clicking the map acts on whatever is under the pointer, so the click
/// selects before the menu opens — otherwise the menu would target whatever
/// happened to be selected before.
fn mapMenuForEvent(view: Id, _: Sel, event: Id) callconv(.c) Id {
    const index = nodeUnderMouse(view, event) orelse return null;
    state.selected = index;
    revealInOutline(index);
    msg(void, view, "setNeedsDisplay:", .{true});
    describeNode(index, "Selected");
    return state.context_menu;
}

fn installTracking(view: Id) void {
    const area = msg(
        Id,
        objc.alloc("NSTrackingArea"),
        "initWithRect:options:owner:userInfo:",
        .{
            CGRect.make(0, 0, 0, 0),
            tracking_mouse_moved | tracking_mouse_entered_exited |
                tracking_active_in_key_window | tracking_in_visible_rect,
            view,
            @as(Id, null),
        },
    );
    msg(void, view, "addTrackingArea:", .{area});
}

const Column = struct {
    id: [:0]const u8,
    title: [:0]const u8,
    width: f64,
    right: bool = false,
};

const outline_columns = [_]Column{
    .{ .id = "name", .title = "Name", .width = 240 },
    .{ .id = "bar", .title = "Size Proportion", .width = 104 },
    .{ .id = "percent", .title = "Percentage", .width = 74, .right = true },
    .{ .id = "physical", .title = "On Disk", .width = 84, .right = true },
    .{ .id = "logical", .title = "Logical", .width = 84, .right = true },
    .{ .id = "files", .title = "Files", .width = 60, .right = true },
    .{ .id = "items", .title = "Items", .width = 58, .right = true },
};

fn buildOutline(frame: CGRect) Id {
    const scroll = msg(Id, objc.alloc("NSScrollView"), "initWithFrame:", .{frame});
    msg(void, scroll, "setHasVerticalScroller:", .{true});
    msg(void, scroll, "setHasHorizontalScroller:", .{true});
    msg(void, scroll, "setAutohidesScrollers:", .{true});
    msg(void, scroll, "setAutoresizingMask:", .{view_width_sizable | view_height_sizable});

    const outline = msg(Id, objc.alloc("NSOutlineView"), "initWithFrame:", .{frame});
    msg(void, outline, "setAllowsColumnResizing:", .{true});
    msg(void, outline, "setUsesAlternatingRowBackgroundColors:", .{true});
    msg(void, outline, "setRowSizeStyle:", .{row_size_style_small});
    msg(void, outline, "setIndentationPerLevel:", .{layout.indent_per_level});
    msg(void, outline, "setColumnAutoresizingStyle:", .{column_autoresizing_first_only});

    var name_column: Id = null;
    for (outline_columns) |spec| {
        const column = msg(Id, objc.alloc("NSTableColumn"), "initWithIdentifier:", .{
            columnIdentifier(spec.id),
        });
        msg(void, column, "setWidth:", .{spec.width});
        msg(void, column, "setMinWidth:", .{layout.min_column_width});
        const header = msg(Id, column, "headerCell", .{});
        msg(void, header, "setStringValue:", .{objc.str(spec.title)});
        if (spec.right) {
            msg(void, header, "setAlignment:", .{text_alignment_right});
            const cell = msg(Id, column, "dataCell", .{});
            msg(void, cell, "setAlignment:", .{text_alignment_right});
        }
        if (std.mem.eql(u8, spec.id, "bar")) {
            const level = msg(Id, msg(Id, objc.getClass("NSLevelIndicatorCell"), "alloc", .{}), "initWithLevelIndicatorStyle:", .{level_indicator_continuous_capacity});
            msg(void, level, "setMinValue:", .{@as(f64, 0)});
            msg(void, level, "setMaxValue:", .{@as(f64, 1)});
            msg(void, column, "setDataCell:", .{level});
        } else {
            const cell = msg(Id, column, "dataCell", .{});
            msg(void, cell, "setLineBreakMode:", .{line_break_by_truncating_middle});
        }
        msg(void, outline, "addTableColumn:", .{column});
        if (std.mem.eql(u8, spec.id, "name")) name_column = column;
    }
    msg(void, outline, "setOutlineTableColumn:", .{name_column});
    msg(void, outline, "setDataSource:", .{state.delegate});
    msg(void, outline, "setDelegate:", .{state.delegate});
    msg(void, outline, "setMenu:", .{state.context_menu});

    msg(void, scroll, "setDocumentView:", .{outline});
    state.outline = outline;
    return scroll;
}

/// NSTableColumn identifiers are NSStrings.
fn columnIdentifier(id: [:0]const u8) Id {
    return objc.str(id);
}

const ext_columns = [_]Column{
    .{ .id = "ext", .title = "Extension", .width = 86 },
    .{ .id = "color", .title = "Color", .width = 40 },
    .{ .id = "bytes", .title = "Size", .width = 78, .right = true },
    .{ .id = "count", .title = "Files", .width = 56, .right = true },
};

fn buildExtensionList(frame: CGRect) Id {
    const scroll = msg(Id, objc.alloc("NSScrollView"), "initWithFrame:", .{frame});
    msg(void, scroll, "setHasVerticalScroller:", .{true});
    msg(void, scroll, "setAutohidesScrollers:", .{true});
    msg(void, scroll, "setAutoresizingMask:", .{view_width_sizable | view_height_sizable});

    const table = msg(Id, objc.alloc("NSTableView"), "initWithFrame:", .{frame});
    msg(void, table, "setUsesAlternatingRowBackgroundColors:", .{true});
    msg(void, table, "setRowSizeStyle:", .{row_size_style_small});
    msg(void, table, "setColumnAutoresizingStyle:", .{column_autoresizing_first_only});

    for (ext_columns) |spec| {
        const column = msg(Id, objc.alloc("NSTableColumn"), "initWithIdentifier:", .{columnIdentifier(spec.id)});
        msg(void, column, "setWidth:", .{spec.width});
        const header = msg(Id, column, "headerCell", .{});
        msg(void, header, "setStringValue:", .{objc.str(spec.title)});
        if (spec.right) {
            msg(void, header, "setAlignment:", .{text_alignment_right});
            const cell = msg(Id, column, "dataCell", .{});
            msg(void, cell, "setAlignment:", .{text_alignment_right});
        }
        msg(void, table, "addTableColumn:", .{column});
    }
    msg(void, table, "setDataSource:", .{state.delegate});
    msg(void, table, "setDelegate:", .{state.delegate});
    msg(void, scroll, "setDocumentView:", .{table});
    state.ext_table = table;
    return scroll;
}

// ---------------------------------------------------------------------------
// Menu
// ---------------------------------------------------------------------------

fn installMenuBar(app: Id) void {
    const main_menu = objc.new("NSMenu");

    const app_item = objc.new("NSMenuItem");
    msg(void, main_menu, "addItem:", .{app_item});
    const app_menu = objc.new("NSMenu");
    addItem(app_menu, "About MacDirStat", "orderFrontStandardAboutPanel:", "");
    addSeparator(app_menu);
    // Services, Hide and Quit are what makes the application menu feel like
    // one rather than a stub with a Quit item.
    const services_item = msg(Id, objc.alloc("NSMenuItem"), "initWithTitle:action:keyEquivalent:", .{
        objc.str("Services"), @as(Sel, null), objc.str(""),
    });
    const services_menu = objc.new("NSMenu");
    msg(void, services_item, "setSubmenu:", .{services_menu});
    msg(void, app_menu, "addItem:", .{services_item});
    msg(void, app, "setServicesMenu:", .{services_menu});
    addSeparator(app_menu);
    addItem(app_menu, "Hide MacDirStat", "hide:", "h");
    const hide_others = msg(Id, objc.alloc("NSMenuItem"), "initWithTitle:action:keyEquivalent:", .{
        objc.str("Hide Others"), objc.sel("hideOtherApplications:"), objc.str("h"),
    });
    // Command-Option-H, the standard equivalent.
    msg(void, hide_others, "setKeyEquivalentModifierMask:", .{@as(NSUInteger, (1 << 20) | (1 << 19))});
    msg(void, app_menu, "addItem:", .{hide_others});
    addItem(app_menu, "Show All", "unhideAllApplications:", "");
    addSeparator(app_menu);
    addItem(app_menu, "Quit MacDirStat", "terminate:", "q");
    msg(void, app_item, "setSubmenu:", .{app_menu});

    const file_item = objc.new("NSMenuItem");
    msg(void, main_menu, "addItem:", .{file_item});
    const file_menu = msg(Id, objc.alloc("NSMenu"), "initWithTitle:", .{objc.str("File")});
    addTargetedItem(file_menu, "Open Folder…", "openFolder:", "o");
    addTargetedItem(file_menu, "Scan Home Folder", "scanHome:", "h");
    addTargetedItem(file_menu, "Rescan", "rescan:", "r");
    msg(void, file_item, "setSubmenu:", .{file_menu});

    const view_item = objc.new("NSMenuItem");
    msg(void, main_menu, "addItem:", .{view_item});
    const view_menu = msg(Id, objc.alloc("NSMenu"), "initWithTitle:", .{objc.str("View")});
    addTargetedItem(view_menu, "Zoom Into Selection", "zoomIntoSelection:", "]");
    addTargetedItem(view_menu, "Zoom Out", "zoomOut:", "[");
    addSeparator(view_menu);
    addTargetedItem(view_menu, "Look Inside Bundles", "toggleBundles:", "b");
    addTargetedItem(view_menu, "Size by Logical Instead of On-Disk", "toggleMetric:", "p");
    msg(void, view_item, "setSubmenu:", .{view_menu});

    const edit_item = objc.new("NSMenuItem");
    msg(void, main_menu, "addItem:", .{edit_item});
    const edit_menu = msg(Id, objc.alloc("NSMenu"), "initWithTitle:", .{objc.str("Edit")});
    addItem(edit_menu, "Cut", "cut:", "x");
    addItem(edit_menu, "Copy", "copy:", "c");
    addItem(edit_menu, "Paste", "paste:", "v");
    addItem(edit_menu, "Select All", "selectAll:", "a");
    msg(void, edit_item, "setSubmenu:", .{edit_menu});

    const clean_item = objc.new("NSMenuItem");
    msg(void, main_menu, "addItem:", .{clean_item});
    const clean_menu = msg(Id, objc.alloc("NSMenu"), "initWithTitle:", .{objc.str("Clean Up")});
    addTargetedItem(clean_menu, "Reveal in Finder", "revealInFinder:", "e");
    addTargetedItem(clean_menu, "Move to Trash", "moveToTrash:", "\u{8}");
    msg(void, clean_item, "setSubmenu:", .{clean_menu});

    const window_item = objc.new("NSMenuItem");
    msg(void, main_menu, "addItem:", .{window_item});
    const window_menu = msg(Id, objc.alloc("NSMenu"), "initWithTitle:", .{objc.str("Window")});
    addItem(window_menu, "Minimize", "performMiniaturize:", "m");
    addItem(window_menu, "Zoom", "performZoom:", "");
    addSeparator(window_menu);
    addItem(window_menu, "Bring All to Front", "arrangeInFront:", "");
    msg(void, window_item, "setSubmenu:", .{window_menu});
    // Lets AppKit keep the window list in it, which is what the menu is for.
    msg(void, app, "setWindowsMenu:", .{window_menu});

    msg(void, app, "setMainMenu:", .{main_menu});
}

fn addItem(menu: Id, comptime title: [:0]const u8, comptime action: [:0]const u8, comptime key: [:0]const u8) void {
    const item = msg(Id, objc.alloc("NSMenuItem"), "initWithTitle:action:keyEquivalent:", .{
        objc.str(title), objc.sel(action), objc.str(key),
    });
    msg(void, menu, "addItem:", .{item});
}

fn addTargetedItem(menu: Id, comptime title: [:0]const u8, comptime action: [:0]const u8, comptime key: [:0]const u8) void {
    const item = msg(Id, objc.alloc("NSMenuItem"), "initWithTitle:action:keyEquivalent:", .{
        objc.str(title), objc.sel(action), objc.str(key),
    });
    msg(void, item, "setTarget:", .{state.delegate});
    msg(void, menu, "addItem:", .{item});
}

fn addSeparator(menu: Id) void {
    const sep = msg(Id, objc.getClass("NSMenuItem"), "separatorItem", .{});
    msg(void, menu, "addItem:", .{sep});
}

// ---------------------------------------------------------------------------
// Scanning
// ---------------------------------------------------------------------------

fn startScan(path: []const u8) void {
    releaseScan();

    const gpa = state.gpa;
    state.tree = model.Tree.init(gpa) catch return;
    const scanner = gpa.create(scan.Scanner) catch return;
    scanner.* = scan.Scanner.init(gpa, &state.tree.?, .{ .exclude = state.exclude });
    state.scanner = scanner;
    state.scan_done.store(false, .release);
    state.phase = .scanning;
    state.scan_started_ns = clock.nanos();
    state.selected = model.none;
    state.map_root = model.none;
    state.ticks = 0;

    scanner.start(path) catch {
        setStatus("Could not open that folder.");
        releaseScan();
        return;
    };
    // `start` is what assigns the root node, so the map can only be pointed at
    // it afterwards.
    state.map_root = state.tree.?.root;
    state.watcher = std.Thread.spawn(.{}, watchScan, .{scanner}) catch null;
    setBusy(true);
    setStatus("Measuring…");
    msg(void, state.map_view, "setNeedsDisplay:", .{true});
    updateWindowTitle();
}

/// Load the built-in synthetic tree instead of measuring anything.
fn startDemo() void {
    releaseScan();
    state.tree = model.Tree.init(state.gpa) catch return;
    demo.build(state.treePtr()) catch {
        setStatus("Could not build the demo tree.");
        return;
    };
    state.scan_ms = 0;
    finishScan();
    setStatus("Demonstration data — nothing on this machine was measured.");
}

fn watchScan(scanner: *scan.Scanner) void {
    scanner.finish();
    state.scan_done.store(true, .release);
}

fn releaseScan() void {
    if (state.scanner) |scanner| {
        scanner.cancel();
        if (state.watcher) |t| t.join();
        state.watcher = null;
        scanner.deinit();
        state.gpa.destroy(scanner);
        state.scanner = null;
    }
    if (state.table) |*t| {
        t.deinit();
        state.table = null;
    }
    if (state.tree) |*t| {
        t.deinit();
        state.tree = null;
    }
    state.phase = .idle;
}

fn finishScan() void {
    const gpa = state.gpa;
    state.scan_ms = @as(f64, @floatFromInt(clock.nanos() -| state.scan_started_ns)) / 1e6;

    if (state.table) |*t| {
        t.deinit();
        state.table = null;
    }
    state.table = extensions.build(gpa, state.treePtr(), state.bundles_opaque, state.metric) catch null;
    state.phase = .ready;
    setBusy(false);
    state.map_root = state.tree.?.root;
    state.selected = state.tree.?.root;
    state.map_dirty = true;

    msg(void, state.outline, "reloadData", .{});
    msg(void, state.ext_table, "reloadData", .{});
    // Expanding the root is what people expect to see first.
    const root_item = nodeItem(state.tree.?.root);
    msg(void, state.outline, "expandItem:", .{root_item});
    msg(void, state.map_view, "setNeedsDisplay:", .{true});
    updateWindowTitle();
    reportTotals();
    refreshStatusPanes();

    if (state.snapshot_path != null and state.snapshot_delay == 0) scheduleSnapshot(timing.snapshot_settle);
}

/// Give AppKit a few run-loop turns to lay out and draw before capturing.
fn scheduleSnapshot(delay: f64) void {
    _ = msg(
        Id,
        objc.getClass("NSTimer"),
        "scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:",
        .{ delay, state.delegate, objc.sel("captureSnapshot:"), @as(Id, null), false },
    );
}

fn onCaptureSnapshot(_: Id, _: Sel, _: Id) callconv(.c) void {
    const path = state.snapshot_path orelse return;
    const view = msg(Id, state.window, "contentView", .{});
    const bounds = msg(CGRect, view, "bounds", .{});

    const rep = msg(Id, view, "bitmapImageRepForCachingDisplayInRect:", .{bounds});
    if (rep != null) {
        msg(void, view, "cacheDisplayInRect:toBitmapImageRep:", .{ bounds, rep });
        const empty = msg(Id, objc.getClass("NSDictionary"), "dictionary", .{});
        const data = msg(Id, rep, "representationUsingType:properties:", .{ bitmap_file_type_png, empty });
        const ok = msg(bool, data, "writeToFile:atomically:", .{ objc.strLen(path), true });
        std.debug.print("snapshot {s}: {s}\n", .{ path, if (ok) "written" else "failed" });
    }
    msg(void, msg(Id, objc.getClass("NSApplication"), "sharedApplication", .{}), "terminate:", .{@as(Id, null)});
}

fn reportTotals() void {
    const tree = state.treePtr();
    const root = tree.totalsOf(tree.root);
    var logical_buf: [32]u8 = undefined;
    var physical_buf: [32]u8 = undefined;
    var text: [512]u8 = undefined;
    const line = std.fmt.bufPrintZ(&text, "Ready — {d} files in {d} folders, {s} logical, scanned in {d:.1} s", .{
        root.files,
        root.dirs,
        format.bytes(root.logical, &logical_buf),
        state.scan_ms / 1000.0,
    }) catch return;
    _ = &physical_buf;
    setStatus(line);
}

/// Show or hide the busy indicator, moving the text aside to make room rather
/// than padding every message with spaces.
fn setBusy(busy: bool) void {
    if (state.spinner == null) return;
    if (busy) {
        msg(void, state.spinner, "startAnimation:", .{@as(Id, null)});
    } else {
        msg(void, state.spinner, "stopAnimation:", .{@as(Id, null)});
    }
    if (state.status == null) return;
    var frame = msg(CGRect, state.status, "frame", .{});
    const inset: f64 = if (busy) layout.status_busy_inset else layout.status_inset;
    const right = frame.origin.x + frame.size.width;
    frame.origin.x = inset;
    frame.size.width = right - inset;
    msg(void, state.status, "setFrame:", .{frame});
}

fn setStatus(text: []const u8) void {
    if (state.status == null) return;
    var buf: [2560]u8 = undefined;
    const line = std.fmt.bufPrintZ(&buf, "{s}", .{text}) catch return;
    msg(void, state.status, "setStringValue:", .{objc.str(line)});
}

fn updateWindowTitle() void {
    if (!state.hasTree()) return;
    var buf: [1024]u8 = undefined;
    const prefix = if (state.phase == .scanning) "Measuring " else "";
    const title = std.fmt.bufPrintZ(&buf, "MacDirStat — {s}{s}", .{
        prefix, state.tree.?.root_path,
    }) catch return;
    msg(void, state.window, "setTitle:", .{objc.str(title)});
}

// ---------------------------------------------------------------------------
// Node <-> NSNumber
// ---------------------------------------------------------------------------

/// The outline view addresses rows by object. `NSNumber` compares by value, so
/// a fresh instance for the same index is still the same item as far as
/// expansion state is concerned, and only visible rows ever allocate one.
fn nodeItem(index: u32) Id {
    return msg(Id, objc.getClass("NSNumber"), "numberWithUnsignedInt:", .{@as(u32, index)});
}

fn itemNode(item: Id) u32 {
    if (item == null) return model.none;
    return msg(u32, item, "unsignedIntValue", .{});
}

// ---------------------------------------------------------------------------
// Delegate methods
// ---------------------------------------------------------------------------

fn terminateAfterLastWindow(_: Id, _: Sel, _: Id) callconv(.c) bool {
    return true;
}

fn onTick(_: Id, _: Sel, _: Id) callconv(.c) void {
    switch (state.phase) {
        .scanning => {
            if (state.scan_done.load(.acquire)) {
                if (state.watcher) |t| {
                    t.join();
                    state.watcher = null;
                }
                finishScan();
                return;
            }
            const scanner = state.scanner orelse return;
            var buf: [256]u8 = undefined;
            var size_buf: [32]u8 = undefined;
            // Report the same number the map is sized by, not the logical one.
            const on_disk = if (state.tree) |*t| t.totalsOf(t.root).physical else 0;
            const line = std.fmt.bufPrintZ(&buf, "Measuring…   {d} folders   ·   {d} files   ·   {s} on disk   ·   {d:.0} s", .{
                scanner.progress.dirs.load(.monotonic),
                scanner.progress.files.load(.monotonic),
                format.bytes(on_disk, &size_buf),
                @as(f64, @floatFromInt(clock.nanos() -| state.scan_started_ns)) / 1e9,
            }) catch return;
            setStatus(line);
            refreshStatusPanes();

            // Redraw the partial tree a few times a second. Every tick would
            // spend more time laying out the map than walking the disk.
            state.ticks += 1;
            if (state.ticks % timing.redraw_every_ticks == 0) {
                state.map_dirty = true;
                msg(void, state.outline, "reloadData", .{});
                if (state.tree) |*t| {
                    if (t.childCount(t.root) != 0) {
                        msg(void, state.outline, "expandItem:", .{nodeItem(t.root)});
                    }
                }
            }
            msg(void, state.map_view, "setNeedsDisplay:", .{true});
        },
        .idle, .ready => {},
    }
}

fn onOpenFolder(_: Id, _: Sel, _: Id) callconv(.c) void {
    const panel = msg(Id, objc.getClass("NSOpenPanel"), "openPanel", .{});
    msg(void, panel, "setCanChooseDirectories:", .{true});
    msg(void, panel, "setCanChooseFiles:", .{false});
    msg(void, panel, "setAllowsMultipleSelection:", .{false});
    msg(void, panel, "setMessage:", .{objc.str("Choose a folder or volume to measure")});
    const response = msg(NSInteger, panel, "runModal", .{});
    if (response != modal_response_ok) return;
    const url = msg(Id, panel, "URL", .{});
    const path = msg(Id, url, "path", .{});
    startScan(objc.utf8(path));
}

fn onScanHome(_: Id, _: Sel, _: Id) callconv(.c) void {
    const home = msg(Id, objc.getClass("NSFileManager"), "defaultManager", .{});
    const url = msg(Id, home, "homeDirectoryForCurrentUser", .{});
    const path = msg(Id, url, "path", .{});
    startScan(objc.utf8(path));
}

fn onRescan(_: Id, _: Sel, _: Id) callconv(.c) void {
    if (!state.hasTree()) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = state.tree.?.root_path;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    startScan(buf[0..path.len]);
}

fn onToggleBundles(_: Id, _: Sel, _: Id) callconv(.c) void {
    state.bundles_opaque = !state.bundles_opaque;
    if (!state.hasTree()) return;
    if (state.table) |*t| {
        t.deinit();
        state.table = null;
    }
    state.table = extensions.build(state.gpa, state.treePtr(), state.bundles_opaque, state.metric) catch null;
    state.map_dirty = true;
    msg(void, state.outline, "reloadData", .{});
    msg(void, state.ext_table, "reloadData", .{});
    msg(void, state.map_view, "setNeedsDisplay:", .{true});
}

fn onToggleMetric(_: Id, _: Sel, _: Id) callconv(.c) void {
    state.metric = if (state.metric == .physical) .logical else .physical;
    if (state.phase == .ready) {
        // Ranking, extension totals and the map all key off the metric. Only
        // re-rank if the order was following the size, not some other column.
        if (state.sort_key == .size) {
            state.sort_key = .{ .size = state.metric };
            state.treePtr().sortChildren(state.sort_key, state.sort_ascending);
        }
        if (state.table) |*t| {
            t.deinit();
            state.table = null;
        }
        state.table = extensions.build(state.gpa, state.treePtr(), state.bundles_opaque, state.metric) catch null;
        msg(void, state.outline, "reloadData", .{});
        msg(void, state.ext_table, "reloadData", .{});
    }
    state.map_dirty = true;
    refreshStatusPanes();
    msg(void, state.map_view, "setNeedsDisplay:", .{true});
    setStatus(if (state.metric == .physical)
        "Sizing by physical size — what the volume actually gives up."
    else
        "Sizing by logical size — what files claim; sparse files look far larger than they are.");
}

fn onZoomIn(_: Id, _: Sel, _: Id) callconv(.c) void {
    if (!state.hasTree()) return;
    if (state.selected == model.none) return;
    const node = state.tree.?.get(state.selected);
    if (node.kind != .dir or node.children_len == 0) return;
    state.map_root = state.selected;
    state.map_dirty = true;
    msg(void, state.map_view, "setNeedsDisplay:", .{true});
}

fn onZoomOut(_: Id, _: Sel, _: Id) callconv(.c) void {
    if (!state.hasTree()) return;
    if (state.map_root == model.none or state.map_root == state.tree.?.root) return;
    state.map_root = state.tree.?.get(state.map_root).parent;
    state.map_dirty = true;
    msg(void, state.map_view, "setNeedsDisplay:", .{true});
}

fn onRevealInFinder(_: Id, _: Sel, _: Id) callconv(.c) void {
    const path = selectedPath() orelse return;
    const workspace = msg(Id, objc.getClass("NSWorkspace"), "sharedWorkspace", .{});
    msg(void, workspace, "selectFile:inFileViewerRootedAtPath:", .{
        objc.strLen(path), objc.str(""),
    });
}

fn onMoveToTrash(_: Id, _: Sel, _: Id) callconv(.c) void {
    const path = selectedPath() orelse return;

    const alert = objc.new("NSAlert");
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrintZ(&buf, "Move “{s}” to the Trash?", .{
        std.fs.path.basename(path),
    }) catch return;
    msg(void, alert, "setMessageText:", .{objc.str(text)});
    msg(void, alert, "setInformativeText:", .{objc.str("The scan will not update until you rescan.")});
    _ = msg(Id, alert, "addButtonWithTitle:", .{objc.str("Move to Trash")});
    _ = msg(Id, alert, "addButtonWithTitle:", .{objc.str("Cancel")});
    if (msg(NSInteger, alert, "runModal", .{}) != alert_first_button) return;

    const url = msg(Id, objc.getClass("NSURL"), "fileURLWithPath:", .{objc.strLen(path)});
    const manager = msg(Id, objc.getClass("NSFileManager"), "defaultManager", .{});
    const ok = msg(bool, manager, "trashItemAtURL:resultingItemURL:error:", .{
        url, @as(Id, null), @as(Id, null),
    });
    setStatus(if (ok) "Moved to Trash. Rescan to update sizes." else "Could not move that item to the Trash.");
}

/// The row a context-menu action applies to: whatever was right-clicked, or
/// the selection when the menu was opened some other way.
fn targetNode() u32 {
    if (state.outline != null) {
        const clicked = msg(NSInteger, state.outline, "clickedRow", .{});
        if (clicked >= 0) {
            const item = msg(Id, state.outline, "itemAtRow:", .{clicked});
            const index = itemNode(item);
            if (index != model.none) return index;
        }
    }
    return state.selected;
}

fn onCopyPath(_: Id, _: Sel, _: Id) callconv(.c) void {
    const path = selectedPath() orelse return;
    const board = msg(Id, objc.getClass("NSPasteboard"), "generalPasteboard", .{});
    msg(void, board, "clearContents", .{});
    _ = msg(bool, board, "setString:forType:", .{ objc.strLen(path), objc.str("public.utf8-plain-text") });
    setStatus("Path copied.");
}

fn selectedPath() ?[]const u8 {
    if (!state.hasTree()) return null;
    if (state.selected == model.none) return null;
    const index = targetNode();
    if (index == model.none) return null;
    const S = struct {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
    };
    return state.tree.?.pathOf(index, &S.buf) catch null;
}

// ---------------------------------------------------------------------------
// Outline view data source
// ---------------------------------------------------------------------------

fn outlineNumberOfChildren(_: Id, _: Sel, _: Id, item: Id) callconv(.c) NSInteger {
    if (!state.hasTree()) return 0;
    const tree = state.treePtr();
    if (item == null) return 1; // the scan root itself
    const index = itemNode(item);
    if (index == model.none) return 0;
    const node = tree.get(index);
    if (node.kind != .dir or (state.bundles_opaque and node.flags.bundle)) return 0;
    return @intCast(tree.childCount(index));
}

fn outlineChild(_: Id, _: Sel, _: Id, index: NSInteger, item: Id) callconv(.c) Id {
    if (!state.hasTree()) return null;
    const tree = state.treePtr();
    if (item == null) return nodeItem(tree.root);
    const parent = itemNode(item);
    if (parent == model.none) return null;
    if (index < 0 or index >= tree.childCount(parent)) return null;
    return nodeItem(tree.sortedChild(parent, @intCast(index)));
}

fn outlineIsExpandable(_: Id, _: Sel, _: Id, item: Id) callconv(.c) bool {
    if (!state.hasTree()) return false;
    const index = itemNode(item);
    if (index == model.none) return false;
    const tree = state.treePtr();
    const node = tree.get(index);
    if (node.kind != .dir or (state.bundles_opaque and node.flags.bundle)) return false;
    return tree.childCount(index) != 0;
}

fn outlineObjectValue(_: Id, _: Sel, _: Id, column: Id, item: Id) callconv(.c) Id {
    if (!state.hasTree()) return null;
    const index = itemNode(item);
    if (index == model.none) return null;
    const tree = state.treePtr();
    const node = tree.get(index);
    const totals = tree.totalsOf(index);
    const identifier = objc.utf8(msg(Id, column, "identifier", .{}));

    const own = tree.sizeFor(index, state.metric);
    const parent_total = blk: {
        if (node.parent == model.none) break :blk own;
        const p = tree.sizeFor(node.parent, state.metric);
        break :blk if (p == 0) own else p;
    };

    var buf: [512]u8 = undefined;
    if (std.mem.eql(u8, identifier, "name")) {
        var name_buf: [1024]u8 = undefined;
        const name = tree.name(index);
        const suffix: []const u8 = if (node.flags.unreadable)
            "  (no access)"
        else if (node.flags.mount_point)
            "  (other volume)"
        else
            "";
        const text = std.fmt.bufPrintZ(&name_buf, "{s}{s}", .{ name, suffix }) catch return null;
        return objc.str(text);
    } else if (std.mem.eql(u8, identifier, "bar")) {
        const fraction = if (parent_total == 0) @as(f64, 0) else @as(f64, @floatFromInt(own)) /
            @as(f64, @floatFromInt(parent_total));
        return msg(Id, objc.getClass("NSNumber"), "numberWithDouble:", .{fraction});
    } else if (std.mem.eql(u8, identifier, "percent")) {
        return objc.strLen(format.percent(own, parent_total, &buf));
    } else if (std.mem.eql(u8, identifier, "logical")) {
        return objc.strLen(format.bytes(totals.logical, &buf));
    } else if (std.mem.eql(u8, identifier, "physical")) {
        return objc.strLen(format.bytes(totals.physical, &buf));
    } else if (std.mem.eql(u8, identifier, "files")) {
        if (node.kind != .dir) return objc.str("");
        return objc.strLen(format.count(totals.files, &buf));
    } else if (std.mem.eql(u8, identifier, "items")) {
        if (node.kind != .dir) return objc.str("");
        return objc.strLen(format.count(tree.childCount(index), &buf));
    }
    return null;
}

/// Clicking a header sorts by it; clicking the current one reverses.
fn outlineDidClickColumn(_: Id, _: Sel, _: Id, column: Id) callconv(.c) void {
    if (!state.hasTree() or state.phase != .ready) return;
    const identifier = objc.utf8(msg(Id, column, "identifier", .{}));

    const key: model.SortKey = if (std.mem.eql(u8, identifier, "name"))
        .name
    else if (std.mem.eql(u8, identifier, "files"))
        .files
    else if (std.mem.eql(u8, identifier, "items"))
        .items
    else if (std.mem.eql(u8, identifier, "logical"))
        .{ .size = .logical }
    else
        // Size proportion and percentage are the on-disk figure drawn twice.
        .{ .size = .physical };

    if (std.meta.eql(key, state.sort_key)) {
        state.sort_ascending = !state.sort_ascending;
    } else {
        state.sort_key = key;
        // Names read naturally A to Z; every other column is interesting from
        // the largest end.
        state.sort_ascending = key == .name;
    }

    state.treePtr().sortChildren(state.sort_key, state.sort_ascending);
    showSortIndicator(column);
    msg(void, state.outline, "reloadData", .{});
    state.map_dirty = true;
    msg(void, state.map_view, "setNeedsDisplay:", .{true});
}

fn showSortIndicator(column: Id) void {
    // Clear the previous column's arrow before marking the new one.
    const previous = msg(Id, state.outline, "highlightedTableColumn", .{});
    if (previous != null) {
        msg(void, state.outline, "setIndicatorImage:inTableColumn:", .{ @as(Id, null), previous });
    }
    msg(void, state.outline, "setHighlightedTableColumn:", .{column});
    const image = msg(Id, objc.getClass("NSImage"), "imageNamed:", .{
        objc.str(if (state.sort_ascending) "NSAscendingSortIndicator" else "NSDescendingSortIndicator"),
    });
    msg(void, state.outline, "setIndicatorImage:inTableColumn:", .{ image, column });
}

fn outlineSelectionChanged(_: Id, _: Sel, _: Id) callconv(.c) void {
    if (!state.hasTree()) return;
    const row = msg(NSInteger, state.outline, "selectedRow", .{});
    if (row < 0) return;
    const item = msg(Id, state.outline, "itemAtRow:", .{row});
    const index = itemNode(item);
    if (index == model.none) return;
    state.selected = index;
    msg(void, state.map_view, "setNeedsDisplay:", .{true});
    describeNode(index, "Selected");
}

fn describeNode(index: u32, comptime prefix: [:0]const u8) void {
    const tree = state.treePtr();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = tree.pathOf(index, &path_buf) catch tree.name(index);
    const totals = tree.totalsOf(index);
    var logical_buf: [32]u8 = undefined;
    var physical_buf: [32]u8 = undefined;
    var line: [2048]u8 = undefined;
    const text = std.fmt.bufPrintZ(&line, prefix ++ ": {s}  ·  {s} on disk  ·  {s} logical", .{
        path,
        format.bytes(totals.physical, &physical_buf),
        format.bytes(totals.logical, &logical_buf),
    }) catch return;
    setStatus(text);
}

// ---------------------------------------------------------------------------
// Extension table data source
// ---------------------------------------------------------------------------

fn tableRowCount(_: Id, _: Sel, _: Id) callconv(.c) NSInteger {
    const table = state.table orelse return 0;
    if (table.entries.len == 0) return 0;
    return @intCast(table.entries.len - 1); // slot 0 is the catch-all
}

fn tableObjectValue(_: Id, _: Sel, _: Id, column: Id, row: NSInteger) callconv(.c) Id {
    const table = state.table orelse return null;
    const i: usize = @intCast(row + 1);
    if (i >= table.entries.len) return null;
    const entry = table.entries[i];
    const identifier = objc.utf8(msg(Id, column, "identifier", .{}));
    var buf: [64]u8 = undefined;

    if (std.mem.eql(u8, identifier, "ext")) {
        return objc.strLen(entry.name());
    } else if (std.mem.eql(u8, identifier, "color")) {
        return colorSwatch(entry.color);
    } else if (std.mem.eql(u8, identifier, "bytes")) {
        return objc.strLen(format.bytes(entry.bytes, &buf));
    } else if (std.mem.eql(u8, identifier, "count")) {
        return objc.strLen(format.count(entry.count, &buf));
    }
    return null;
}

/// A coloured run of text stands in for the swatch WinDirStat draws, without
/// needing a custom cell class.
fn colorSwatch(color: extensions.Rgba) Id {
    const ns_color = msg(Id, objc.getClass("NSColor"), "colorWithSRGBRed:green:blue:alpha:", .{
        @as(f64, @floatFromInt(color.r)) / 255.0,
        @as(f64, @floatFromInt(color.g)) / 255.0,
        @as(f64, @floatFromInt(color.b)) / 255.0,
        @as(f64, 1.0),
    });
    const attrs = msg(Id, objc.getClass("NSMutableDictionary"), "dictionary", .{});
    msg(void, attrs, "setObject:forKey:", .{ ns_color, objc.str("NSColor") });
    msg(void, attrs, "setObject:forKey:", .{ ns_color, objc.str("NSBackgroundColor") });
    return msg(
        Id,
        msg(Id, objc.alloc("NSAttributedString"), "initWithString:attributes:", .{
            objc.str("██████"), attrs,
        }),
        "autorelease",
        .{},
    );
}

// ---------------------------------------------------------------------------
// Treemap view
// ---------------------------------------------------------------------------

fn mapIsFlipped(_: Id, _: Sel) callconv(.c) bool {
    // Top-left origin, so view coordinates match the canvas directly.
    return true;
}

fn mapAcceptsFirstResponder(_: Id, _: Sel) callconv(.c) bool {
    return true;
}

fn mapDrawRect(view: Id, _: Sel, _: CGRect) callconv(.c) void {
    const bounds = msg(CGRect, view, "bounds", .{});
    const gc = msg(Id, objc.getClass("NSGraphicsContext"), "currentContext", .{});
    const ctx = msg(CGContextRef, gc, "CGContext", .{});
    if (ctx == null) return;

    // Paint the ground unconditionally. Skipping this leaves the pane showing
    // whatever the window server had there, which reads as a broken white slab.
    CGContextSetRGBFillColor(ctx, 0.102, 0.110, 0.125, 1);
    CGContextFillRect(ctx, bounds);

    const drawable = state.hasTree() and switch (state.phase) {
        .ready => true,
        .scanning => state.treePtr().childCount(state.tree.?.root) != 0,
        .idle => false,
    };
    if (!drawable) {
        drawPlaceholder(bounds);
        return;
    }

    // Render at device pixels so the map stays crisp on Retina displays.
    const backing = msg(CGRect, view, "convertRectToBacking:", .{bounds});
    const px_w: u32 = @intFromFloat(@max(1, @round(backing.size.width)));
    const px_h: u32 = @intFromFloat(@max(1, @round(backing.size.height)));

    ensureCanvas(px_w, px_h);
    if (state.canvas == null) return;
    const canvas = &state.canvas.?;

    CGContextSaveGState(ctx);
    CGContextSetInterpolationQuality(ctx, interpolation_none);
    // CoreGraphics draws images bottom-up; the view is flipped, so undo it.
    CGContextTranslateCTM(ctx, 0, bounds.size.height);
    CGContextScaleCTM(ctx, 1, -1);
    if (state.map_image) |image| {
        CGContextDrawImage(ctx, CGRect.make(0, 0, bounds.size.width, bounds.size.height), image);
    }
    CGContextRestoreGState(ctx);

    highlightSelection(ctx, canvas, bounds);
}

/// What the map pane says before there is a map.
fn drawPlaceholder(bounds: CGRect) void {
    var buf: [512]u8 = undefined;
    var size_buf: [32]u8 = undefined;
    const idle_message = "Nothing measured yet.\n\nFile ▸ Open Folder…  (⌘O)      or      Scan Home Folder  (⌘H)";
    const message: [:0]const u8 = switch (state.phase) {
        .scanning => blk: {
            const scanner = state.scanner orelse break :blk "Measuring…";
            break :blk std.fmt.bufPrintZ(
                &buf,
                "Measuring {s}…\n\n{d} folders   ·   {d} files   ·   {s} on disk so far",
                .{
                    if (state.tree) |t| std.fs.path.basename(t.root_path) else "",
                    scanner.progress.dirs.load(.monotonic),
                    scanner.progress.files.load(.monotonic),
                    format.bytes(if (state.tree) |*t| t.totalsOf(t.root).physical else 0, &size_buf),
                },
            ) catch "Measuring…";
        },
        else => idle_message,
    };

    const style = objc.new("NSMutableParagraphStyle");
    msg(void, style, "setAlignment:", .{text_alignment_center});
    const attrs = msg(Id, objc.getClass("NSMutableDictionary"), "dictionary", .{});
    msg(void, attrs, "setObject:forKey:", .{
        msg(Id, objc.getClass("NSFont"), "systemFontOfSize:", .{layout.placeholder_font_size}),
        objc.str("NSFont"),
    });
    msg(void, attrs, "setObject:forKey:", .{
        msg(Id, objc.getClass("NSColor"), "secondaryLabelColor", .{}),
        objc.str("NSColor"),
    });
    msg(void, attrs, "setObject:forKey:", .{ style, objc.str("NSParagraphStyle") });

    const box = CGRect.make(
        0,
        bounds.size.height / 2 - layout.placeholder_box_height / 2,
        bounds.size.width,
        layout.placeholder_box_height,
    );
    msg(void, objc.str(message), "drawInRect:withAttributes:", .{ box, attrs });
    objc.release(style);
}

fn ensureCanvas(px_w: u32, px_h: u32) void {
    const gpa = state.gpa;
    var need_render = state.map_dirty;

    if (state.canvas == null) {
        state.canvas = treemap.Canvas.init(gpa, px_w, px_h) catch return;
        need_render = true;
    } else if (state.canvas.?.width != px_w or state.canvas.?.height != px_h) {
        // The live CGImage reads straight out of the pixel buffer, so it has to
        // go before the reallocation that may move it.
        if (state.map_image) |old| {
            CGImageRelease(old);
            state.map_image = null;
        }
        state.canvas.?.resize(px_w, px_h) catch return;
        need_render = true;
    }
    if (!need_render) return;

    const canvas = &state.canvas.?;
    const table: ?*const extensions.Table = if (state.table) |*t| t else null;
    var renderer = treemap.Renderer.init(gpa, state.treePtr(), table, canvas, .{
        .metric = state.metric,
        .bundles_opaque = state.bundles_opaque,
    });
    defer renderer.deinit();
    renderer.render(state.map_root) catch return;
    if (state.map_image) |old| CGImageRelease(old);
    state.map_image = makeImage(canvas);
    state.map_dirty = false;
}

fn makeImage(canvas: *treemap.Canvas) CGImageRef {
    const space = CGColorSpaceCreateDeviceRGB();
    defer CGColorSpaceRelease(space);
    const bytes = canvas.pixels.len * @sizeOf(extensions.Rgba);
    const provider = CGDataProviderCreateWithData(null, canvas.pixels.ptr, bytes, null);
    defer CGDataProviderRelease(provider);
    return CGImageCreate(
        canvas.width,
        canvas.height,
        8,
        32,
        canvas.width * 4,
        space,
        alpha_none_skip_last,
        provider,
        null,
        false,
        0,
    );
}

fn highlightSelection(ctx: CGContextRef, canvas: *treemap.Canvas, bounds: CGRect) void {
    if (state.selected == model.none) return;
    const scale_x = bounds.size.width / @as(f64, @floatFromInt(canvas.width));
    const scale_y = bounds.size.height / @as(f64, @floatFromInt(canvas.height));

    // The selected node may cover many cells; outline their union.
    var min_x: f64 = std.math.floatMax(f64);
    var min_y: f64 = std.math.floatMax(f64);
    var max_x: f64 = -1;
    var max_y: f64 = -1;
    var found = false;

    const tree = state.treePtr();
    for (cell_store) |cell| {
        if (!isSelfOrDescendant(tree, cell.node, state.selected)) continue;
        found = true;
        min_x = @min(min_x, @as(f64, @floatFromInt(cell.x)));
        min_y = @min(min_y, @as(f64, @floatFromInt(cell.y)));
        max_x = @max(max_x, @as(f64, @floatFromInt(cell.x + cell.w)));
        max_y = @max(max_y, @as(f64, @floatFromInt(cell.y + cell.h)));
    }
    if (!found) return;

    CGContextSaveGState(ctx);
    CGContextSetRGBStrokeColor(ctx, 1, 1, 1, 0.95);
    CGContextSetLineWidth(ctx, 2);
    CGContextStrokeRect(ctx, CGRect.make(
        min_x * scale_x,
        min_y * scale_y,
        (max_x - min_x) * scale_x,
        (max_y - min_y) * scale_y,
    ));
    CGContextRestoreGState(ctx);
}

/// Cells from the most recent render, kept so selection can be outlined.
var cell_store: []treemap.Cell = &.{};

fn isSelfOrDescendant(tree: *const model.Tree, node: u32, ancestor: u32) bool {
    var cur = node;
    var guard: u32 = 0;
    while (cur != model.none and guard < 256) : (guard += 1) {
        if (cur == ancestor) return true;
        cur = tree.get(cur).parent;
    }
    return false;
}

fn mapMouseDown(view: Id, _: Sel, event: Id) callconv(.c) void {
    const index = nodeUnderMouse(view, event) orelse return;
    state.selected = index;
    revealInOutline(index);
    msg(void, view, "setNeedsDisplay:", .{true});
    describeNode(index, "Selected");
}

fn mapMouseMoved(view: Id, _: Sel, event: Id) callconv(.c) void {
    const index = nodeUnderMouse(view, event) orelse return;
    if (index == state.hovered) return;
    state.hovered = index;
    describeNode(index, "Hover");
}

fn mapMouseExited(_: Id, _: Sel, _: Id) callconv(.c) void {
    state.hovered = model.none;
    if (state.phase == .ready) reportTotals();
}

fn nodeUnderMouse(view: Id, event: Id) ?u32 {
    if (!state.hasTree() or state.phase != .ready) return null;
    if (state.canvas == null) return null;
    const canvas = &state.canvas.?;
    const window_point = msg(CGPoint, event, "locationInWindow", .{});
    const local = msg(CGPoint, view, "convertPoint:fromView:", .{ window_point, @as(Id, null) });
    const bounds = msg(CGRect, view, "bounds", .{});
    if (bounds.size.width <= 0 or bounds.size.height <= 0) return null;

    const px = local.x / bounds.size.width * @as(f64, @floatFromInt(canvas.width));
    const py = local.y / bounds.size.height * @as(f64, @floatFromInt(canvas.height));
    return canvas.nodeAt(@intFromFloat(px), @intFromFloat(py));
}

/// Expand the outline down to `index` and select its row.
fn revealInOutline(index: u32) void {
    const tree = state.treePtr();
    var chain: [256]u32 = undefined;
    var depth: usize = 0;
    var cur = index;
    while (cur != model.none and depth < chain.len) {
        chain[depth] = cur;
        depth += 1;
        if (cur == tree.root) break;
        cur = tree.get(cur).parent;
    }
    while (depth > 0) {
        depth -= 1;
        msg(void, state.outline, "expandItem:", .{nodeItem(chain[depth])});
    }
    const row = msg(NSInteger, state.outline, "rowForItem:", .{nodeItem(index)});
    if (row < 0) return;
    const set = msg(Id, objc.getClass("NSIndexSet"), "indexSetWithIndex:", .{@as(NSUInteger, @intCast(row))});
    msg(void, state.outline, "selectRowIndexes:byExtendingSelection:", .{ set, false });
    msg(void, state.outline, "scrollRowToVisible:", .{row});
}
