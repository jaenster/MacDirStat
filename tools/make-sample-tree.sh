#!/bin/bash
# Builds a synthetic home folder for screenshots and manual testing.
#
# Documentation images must never come from a real home directory. This mimics
# the shape of one instead: the same folders, the same lopsided proportions, and
# the same awkward cases a real scan runs into — a sparse disk image, a couple
# of packages, a hard link, a symlink, and a cache full of tiny files.
#
# Sizes are scaled down by roughly two orders of magnitude so it writes a few
# gigabytes rather than a few hundred. Proportions are what the treemap shows,
# and those are kept.
#
#   tools/make-sample-tree.sh /tmp/jaenster
#
# The root shows up under the name of the directory given, so point it at
# something that looks like a home folder.

set -euo pipefail

root="${1:?usage: make-sample-tree.sh <directory>}"
rm -rf "$root"
mkdir -p "$root"

# solid <path> <mebibytes> — real allocated blocks.
solid() {
    mkdir -p "$(dirname "$1")"
    dd if=/dev/zero of="$1" bs=1m count="$2" status=none
}

# sparse <path> <logical GiB> <real mebibytes>
#
# A disk image reserves an enormous range and occupies a fraction of it. This is
# the case that makes logical size a misleading number to sort by.
sparse() {
    mkdir -p "$(dirname "$1")"
    dd if=/dev/zero of="$1" bs=1 count=0 seek="${2}g" status=none
    dd if=/dev/zero of="$1" bs=1m count="$3" conv=notrunc status=none
}

# scatter <directory> <extension> <count> <kibibytes> — the small-file churn
# that caches and dependency trees are made of.
scatter() {
    mkdir -p "$1"
    local i=0
    while [ "$i" -lt "$3" ]; do
        dd if=/dev/zero of="$1/item-$i.$2" bs=1024 count="$4" status=none
        i=$((i + 1))
    done
}

# --- Pictures ---------------------------------------------------------------
mkdir -p "$root/Pictures/Photos Library.photoslibrary/originals"
scatter "$root/Pictures/Photos Library.photoslibrary/originals" heic 240 1400
solid "$root/Pictures/Photos Library.photoslibrary/database.sqlite" 90
scatter "$root/Pictures/Screenshots" png 120 800

# --- Library: the part nobody looks at, and usually should ------------------
scatter "$root/Library/Caches/com.apple.bird" cache 300 220
scatter "$root/Library/Caches/Homebrew" bottle 40 4200
scatter "$root/Library/Application Support/Code/Cache" bin 260 180
scatter "$root/Library/Application Support/Slack/Service Worker" ldb 180 120
scatter "$root/Library/Developer/Xcode/DerivedData/App-abc/Build" o 420 140
solid "$root/Library/Application Support/MobileSync/Backup/device.bak" 380
scatter "$root/Library/Containers/com.example.app/Data" plist 90 30

# --- Virtual machines and containers: enormous logically, less on disk ------
sparse "$root/.docker/Docker.raw" 512 760
sparse "$root/VMs/ubuntu-dev.vmdk" 120 240

# --- Machine learning weights, which are simply large -----------------------
solid "$root/models/llm-7b.safetensors" 700
solid "$root/models/embed.safetensors" 180

# --- Code: the part with an absurd number of files -------------------------
#
# Modelled on a working code directory: a dozen checkouts, each with a
# dependency tree, build output and history. This is what gives the map its
# fine-grained corner and the extension list its long tail.
project() { # project <name> <source ext> <source count> <artifact ext>
    local dir="$root/code/$1"
    scatter "$dir/src" "$2" "$3" 12
    scatter "$dir/tests" "$2" $(( $3 / 4 )) 8
    scatter "$dir/.git/objects" pack 40 700
    scatter "$dir/build" "$4" 70 180
    dd if=/dev/zero of="$dir/README.md" bs=1024 count=6 status=none
    dd if=/dev/zero of="$dir/lockfile.lock" bs=1024 count=40 status=none
}

project engine        zig 220 o
project protocol      zig 130 o
project pathfinding   zig  90 o
project gateway        go 150 a
project telemetry      go  70 a
project crypto-utils    c 110 o
project imaging         c  80 o
project dashboard      ts 260 map
project designsystem   ts 140 map
project scraper        py 120 pyc

# Dependency trees, which is where the file count really comes from.
scatter "$root/code/dashboard/node_modules/.pnpm" js 900 8
scatter "$root/code/designsystem/node_modules/.pnpm" js 600 8
scatter "$root/code/gateway/vendor" go 300 14
scatter "$root/code/engine/zig-cache/o" o 260 120
solid "$root/code/engine/zig-out/libengine.a" 140
solid "$root/code/dashboard/dist/bundle.js" 90
solid "$root/code/imaging/build/imaging.wasm" 55

# --- Downloads: where large files go to be forgotten ------------------------
solid "$root/Downloads/installer.dmg" 540
solid "$root/Downloads/dataset.zip" 310
scatter "$root/Downloads" pdf 25 900

# --- Documents and Desktop --------------------------------------------------
scatter "$root/Documents/Invoices" pdf 60 240
scatter "$root/Documents/notes" md 120 12
scatter "$root/Desktop" png 18 700

# --- Applications -----------------------------------------------------------
mkdir -p "$root/Applications/Editor.app/Contents/MacOS"
solid "$root/Applications/Editor.app/Contents/MacOS/Editor" 260
scatter "$root/Applications/Editor.app/Contents/Resources" nib 60 220

# --- Dotfile caches ---------------------------------------------------------
scatter "$root/.npm/_cacache/content-v2" bin 320 90
scatter "$root/.cargo/registry/cache" crate 140 260

# --- The awkward cases, so the picture shows them ---------------------------
# One inode, two names: counted once, as du does.
ln "$root/Downloads/dataset.zip" "$root/Documents/dataset-copy.zip"
ln -s "../Downloads/installer.dmg" "$root/Desktop/installer.dmg"

printf 'sample home at %s\n' "$root"
printf '  on disk %s, logical %s\n' \
    "$(du -sh "$root" | cut -f1)" \
    "$(find "$root" -type f -print0 | xargs -0 stat -f%z | awk '{s+=$1} END {printf "%.1f GiB", s/1073741824}')"
