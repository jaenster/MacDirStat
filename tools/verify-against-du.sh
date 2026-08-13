#!/bin/bash
# Checks the scanner against the system's own tools.
#
# The interesting failures in a disk-usage tool are not crashes, they are
# plausible wrong numbers: counting a bundle's contents on top of the bundle,
# or a hard-linked file once per name. Both of those shipped here and were
# caught exactly this way, so it runs in CI.
#
#   tools/verify-against-du.sh <binary> <directory>...

set -uo pipefail

binary="${1:?usage: verify-against-du.sh <binary> <directory>...}"
shift

status=0

for target in "$@"; do
    if [ ! -d "$target" ]; then
        printf '  SKIP  %s (not a directory)\n' "$target"
        continue
    fi

    output=$("$binary" --scan "$target" 2>&1) || {
        printf '  FAIL  %s (scan exited non-zero)\n%s\n' "$target" "$output"
        status=1
        continue
    }

    ours_bytes=$(printf '%s\n' "$output" | sed -n 's/^physical.*(\([0-9]*\) bytes)/\1/p')
    ours_files=$(printf '%s\n' "$output" | sed -n 's/^files  *\([0-9]*\)/\1/p')

    # du reports allocated blocks in KiB, and de-duplicates hard links by inode.
    du_kib=$(du -sk "$target" | cut -f1)
    ours_kib=$((ours_bytes / 1024))

    # find -type f excludes symlinks; the scan counts them, so add -type l.
    real_files=$(find "$target" \( -type f -o -type l \) 2>/dev/null | wc -l | tr -d ' ')

    if [ "$ours_kib" != "$du_kib" ]; then
        printf '  FAIL  %s: on-disk %s KiB, du says %s KiB\n' "$target" "$ours_kib" "$du_kib"
        status=1
    elif [ "$ours_files" != "$real_files" ]; then
        printf '  FAIL  %s: %s files, find says %s\n' "$target" "$ours_files" "$real_files"
        status=1
    else
        printf '  ok    %s (%s KiB, %s files)\n' "$target" "$ours_kib" "$ours_files"
    fi
done

if [ "$status" -ne 0 ]; then
    echo "totals disagree with the filesystem"
fi
exit "$status"
