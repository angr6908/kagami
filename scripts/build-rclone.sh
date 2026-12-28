#!/usr/bin/env bash
# Build the rclone that ships inside Kagami.app: upstream rclone at a pinned
# release plus Kagami's patches in patches/rclone/: the OneDrive
# `list_minimal_fields` option (listings ~4x faster) and the `changes`
# backend command (refresh a cached folder from its delta feed).
# Kagami prefers an `rclone` next to its own executable over the system one,
# and works with stock rclone too, just with slower OneDrive refreshes.
#
# Needs git and Go (at least the version in rclone's go.mod).
#
# Usage: build-rclone.sh [output-binary]   (default: target/rclone/rclone)
set -euo pipefail

RCLONE_VERSION=v1.76.1

repo="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$repo/target/rclone/rclone}"
src="$repo/target/rclone/src-$RCLONE_VERSION"

if [[ ! -d "$src/.git" ]]; then
    rm -rf "$src"
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$RCLONE_VERSION" \
        https://github.com/rclone/rclone.git "$src"
fi
# Start from the pristine release each time, then apply every patch.
git -C "$src" checkout --quiet -- .
git -C "$src" clean --quiet -fd
for p in "$repo"/patches/rclone/*.patch; do
    git -C "$src" apply "$p"
done

mkdir -p "$(dirname "$out")"
# No cgo: Kagami never mounts, and a pure-Go binary needs nothing at runtime.
(cd "$src" && CGO_ENABLED=0 go build -trimpath \
    -ldflags "-s -w -X github.com/rclone/rclone/fs.VersionSuffix=kagami" \
    -o "$out" .)
echo "built $("$out" version | head -n1) -> $out"
