# MacDirStat

Disk usage as a treemap, in the shape of [WinDirStat](https://windirstat.net/) —
a directory outline, an extension list, and a cushioned treemap that share a
selection. Written in Zig, talking to AppKit directly through the Objective-C
runtime; no Swift, no Xcode project, no dependencies.

```
zig build run
```

## Using it

`File ▸ Open Folder…` picks something to measure, or pass a path:

```
zig build run -- ~/Projects
```

Click a rectangle in the treemap and the outline expands to it; select a row in
the outline and the treemap outlines the matching area. `Clean Up ▸ Reveal in
Finder` and `Move to Trash` act on the selection.

`View ▸ Look Inside Bundles` decides whether a `.app` is one item or a tree of
thousands. `View ▸ Show Physical Size` switches which number drives the layout.

There is a headless mode, which is also how the scanner is checked against the
system's own tools:

```
macdirstat --scan ~/Projects --tree
macdirstat --scan ~/Projects --render map.png --width 1600 --height 600
```

## Two size columns

Logical size is what the files say they are; physical size is what they occupy.
They diverge more on macOS than on Windows, because APFS clones share blocks
between files and sparse files reserve less than they claim. A `~/Library` full
of clones can report a logical total several times its physical one. Physical is
the number that matches `du`; logical is the number that matches what you would
copy elsewhere.

## What the scan does and does not count

- **Bundles** (`.app`, `.photoslibrary`, `.xcodeproj`, …) count once, at their
  full size. Descending into them would count their contents twice.
- **Mount points** are not crossed. Scanning `/` therefore stops at
  `/System/Volumes/Data`, which on modern macOS is where your files actually
  live — open that volume, or your home folder, rather than `/`.
- **Symlinks** count as their own small size and are never followed, so a link
  loop cannot inflate a total or hang the walk.
- **Hard links** count once, at the first name reached. The other names still
  appear in the tree, at zero, so a total answers "space recovered if this went
  away" rather than counting one inode several times.

Folders the process cannot open are marked *(no access)* and contribute zero.
Most of `~/Library` needs **Full Disk Access** before it reports anything:
System Settings ▸ Privacy & Security ▸ Full Disk Access. Without it the scan
still completes; it just under-reports, and the status line says how many
folders were skipped.

## How it is put together

| file | what it does |
|-|-|
| `objc.zig` | `objc_msgSend` bridge, selector cache, runtime class building |
| `model.zig` | the node tree: one flat array, indices rather than pointers |
| `scan.zig` | parallel `getattrlistbulk` walk |
| `treemap.zig` | squarified layout plus cushion shading, into an RGBA buffer |
| `extensions.zig` | per-extension totals and colour ranking |
| `ui.zig` | AppKit windows, views, and the delegate trampolines |
| `png.zig` | PNG writer, for `--render` and `--snapshot` |

Three decisions carry most of the design:

**One flat node array.** A directory's children occupy a contiguous run, because
`getattrlistbulk` returns every entry of a directory before anything descends
into one. A child's index is therefore always greater than its parent's, which
makes subtree totals a single backwards pass over the array — no recursion, no
stack, no pointer chasing. Sorting is kept in a parallel `order` array, since
permuting the nodes themselves would invalidate every `parent` index.

**`getattrlistbulk` over `readdir`.** It returns a batch of names *and* their
sizes per syscall, where `readdir` plus `fstatat` costs one syscall per file. On
a large home directory that difference is most of the runtime. Entries are not
fixed-size — a directory carries no file-size attributes and its record is
shorter — so the parser walks the returned-attributes bitmap rather than
assuming a layout.

**The map is drawn, not composed of views.** The treemap is one RGBA buffer the
renderer fills, wrapped as a `CGImage`. A parallel buffer records which node
owns each pixel, so hover and click are an array lookup rather than a search
through rectangles.

## Measured

On an M-series laptop: `/Applications`, 540k files, 1.8 s — about 300k files/s
warm. A home folder of 4.5M files across 660k folders takes ~42 s and ~220 MB
for the tree. Rendering 20k visible cells takes under 4 ms, so resizing and
zooming are immediate.

Both numbers are checked against the system's own tools rather than asserted:
physical totals match `du -sk` byte for byte on trees with and without hard
links, and file counts match `find -type f -o -type l` exactly on `~/.claude`,
`~/code/zig`, and `/Applications`.

## Tests

```
zig build test
```

Covers the scanner against real temporary directories, the treemap's layout and
hit testing, size formatting, and the extension ranking. The UI is checked by
having the app photograph itself:

```
macdirstat --gui ~/Projects --snapshot shot.png
```

which renders the window to a PNG and quits — no screen-recording permission
involved, since a process may always draw its own views.
