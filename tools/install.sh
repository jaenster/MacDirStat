#!/bin/bash
# Installs MacDirStat.app from a GitHub release.
#
#   curl -fsSL https://raw.githubusercontent.com/jaenster/MacDirStat/main/tools/install.sh | bash
#
# Optional: a version as the first argument (`| bash -s v0.1.0`), and PREFIX to
# install somewhere other than /Applications.
#
# Anything piped into a shell should say what it is doing and prove what it
# downloaded, so this prints each step and refuses to install a zip whose
# SHA-256 does not match the one published beside it.

set -euo pipefail

repo="jaenster/MacDirStat"
prefix="${PREFIX:-/Applications}"
app="$prefix/MacDirStat.app"

say() { printf '  %s\n' "$*"; }
die() { printf '\nmacdirstat: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || die "this is a macOS application."

# Rosetta reports x86_64 from a shell that is itself translated, so ask the
# kernel rather than trusting uname on an Apple Silicon machine.
arch="$(uname -m)"
if [ "$arch" != "arm64" ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = "1" ]; then
  arch="arm64"
fi
[ "$arch" = "arm64" ] || die "releases are Apple Silicon only. On Intel, build from source:
  git clone https://github.com/$repo && cd MacDirStat && zig build -Doptimize=ReleaseSafe"

major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 12 ] || die "needs macOS 12 or later (found $(sw_vers -productVersion))."

# Resolve the newest release by following the /latest redirect: no API token,
# no rate limit worth worrying about, and no JSON parser.
requested="${1:-}"
if [ -n "$requested" ]; then
  tag="v${requested#v}"
else
  printf 'MacDirStat\n'
  say "finding the latest release"
  location="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest")"
  tag="${location##*/}"
  case "$tag" in
    v*) ;;
    *) die "could not work out the latest version (got '$tag'). Pass one explicitly." ;;
  esac
fi
version="${tag#v}"
zip="MacDirStat-$version-macos-arm64.zip"
base="https://github.com/$repo/releases/download/$tag"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

say "downloading $tag"
curl -fsL "$base/$zip" -o "$zip" ||
  die "no build for $tag. See https://github.com/$repo/releases"
curl -fsL "$base/SHA256SUMS.txt" -o SHA256SUMS.txt ||
  die "$tag has no SHA256SUMS.txt, so the download cannot be verified. Install by hand
  if you trust it: https://github.com/$repo/releases/tag/$tag"

# grep the line for our file: a future release may ship several archives.
grep " $zip\$" SHA256SUMS.txt > expected.txt || die "$zip is not listed in SHA256SUMS.txt."
shasum -a 256 -c expected.txt >/dev/null 2>&1 ||
  die "checksum mismatch — the download does not match what the release published.
  Nothing was installed."
say "sha256 ok  $(awk '{print $1}' expected.txt)"

ditto -x -k "$zip" unpacked
[ -d unpacked/MacDirStat.app ] || die "the archive did not contain MacDirStat.app."
codesign --verify --strict unpacked/MacDirStat.app 2>/dev/null ||
  die "the signature on the downloaded app is not valid. Nothing was installed."

# Replacing a bundle out from under a running copy leaves it in a broken state,
# so ask it to quit first.
if pgrep -qx macdirstat 2>/dev/null; then
  say "quitting the running copy"
  osascript -e 'quit app "MacDirStat"' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5; do
    pgrep -qx macdirstat 2>/dev/null || break
    sleep 1
  done
fi

mkdir -p "$prefix" 2>/dev/null || true
[ -d "$prefix" ] || die "$prefix does not exist."

# /Applications is group-writable by admins on a stock Mac, so this normally
# needs no password; sudo is the fallback for locked-down machines.
sudo=""
if [ ! -w "$prefix" ]; then
  say "$prefix needs an administrator; you may be asked for your password"
  sudo="sudo"
fi

$sudo rm -rf "$app"
$sudo ditto unpacked/MacDirStat.app "$app"

# The app is ad-hoc signed rather than notarized, so without this macOS reports
# a downloaded copy as damaged.
$sudo xattr -dr com.apple.quarantine "$app" 2>/dev/null || true

say "installed $app"
cat <<EOF

Open it with:
  open -a MacDirStat

Most of ~/Library stays invisible until MacDirStat has Full Disk Access
(System Settings > Privacy & Security > Full Disk Access). Scans work without
it; the status line reports how many folders were skipped.
EOF
