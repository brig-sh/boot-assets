#!/usr/bin/env bash
#
# Fetch the boot assets for this host into the directory hull and brig look in.
#
# hull does this itself (internal/assets), so this script is for the cases hull
# cannot cover: seeding a machine before hull is installed, pinning a specific
# version by hand, or debugging what the registry is actually serving. It writes
# the same files to the same place, so the two are interchangeable.
#
# The default destination follows the runtimes:
#   macOS  ~/.hull/assets
#   Linux  ${XDG_DATA_HOME:-~/.local/share}/brig/assets
# and BRIG_BOOT_ASSETS / HULL_BOOT_ASSETS override it, as they do there.
#
# Usage: ./pull-bundle.sh [VERSION] [DEST_DIR]
#   FLAVOR=nested pulls the nested bundle instead of the default one.
set -euo pipefail

REGISTRY="${REGISTRY:-ghcr.io/brig-sh}"
REPO="${REPO:-boot-assets}"

version="${1:-}"
dest="${2:-${HULL_BOOT_ASSETS:-${BRIG_BOOT_ASSETS:-}}}"

case "$(uname -s)" in
  Darwin) os=darwin; default_dest="$HOME/.hull/assets" ;;
  Linux)  os=linux;  default_dest="${XDG_DATA_HOME:-$HOME/.local/share}/brig/assets" ;;
  *) echo "ERROR: unsupported host OS $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
  arm64|aarch64) arch=arm64 ;;
  x86_64|amd64)  arch=amd64 ;;
  *) echo "ERROR: unsupported host arch $(uname -m)" >&2; exit 1 ;;
esac
[ -n "$dest" ] || dest="$default_dest"

platform="$os-$arch"
case "${FLAVOR:-}" in
  "") ;;
  nested) platform="$platform-nested" ;;
  *) echo "ERROR: unknown FLAVOR '$FLAVOR' (want: empty or nested)" >&2; exit 1 ;;
esac
# The moving tag when no version is given; the immutable one when there is.
tag="$platform"
[ -n "$version" ] && tag="$version-$platform"

command -v oras >/dev/null || { echo "ERROR: oras is required (https://oras.land)" >&2; exit 1; }

mkdir -p "$dest"
echo ">> pulling $REGISTRY/$REPO:$tag into $dest"
oras pull "$REGISTRY/$REPO:$tag" --output "$dest"

echo ">> OK."
ls -l "$dest"
