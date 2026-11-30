#!/usr/bin/env bash
#
# Print the kernel's inputs hash: 16 hex characters over everything that
# decides the kernel build-kernel.sh produces for a profile and architecture.
#
#   kernel/inputs-hash.sh <profile> <arch>
#
# The published kernel is tagged <profile>-<arch>-<kver>-i<hash>, so the bundle
# build finds the kernel for the tree it is building by computing the same hash,
# and a change that does not touch the kernel (the initrd, the urunc pin) finds
# the kernel already there instead of building it again.
#
# The inputs: build-kernel.sh, the signing keys in kernel/keys, and the PINS
# lines the kernel build reads (KVER, KVER_SHA256, the Rust toolchain pins).
# Adding an input to the build means adding it here, or a changed kernel keeps
# the old tag and the bundles keep shipping the old one.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 <profile> <arch>" >&2; exit 2; }
profile="$1"
arch="$2"
case "$arch" in
  aarch64) arch=arm64 ;;
  amd64) arch=x86_64 ;;
esac

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/.." && pwd)"

if command -v sha256sum >/dev/null; then
  sha() { sha256sum | cut -d" " -f1; }
else
  sha() { shasum -a 256 | cut -d" " -f1; }
fi

{
  printf 'profile=%s\narch=%s\n' "$profile" "$arch"
  grep -E '^(KVER|KVER_SHA256|RUST_CHANNEL|BINDGEN_VERSION|RUST_IMAGE|RUST_IMAGE_DIGEST_AMD64|RUST_IMAGE_DIGEST_ARM64)=' \
    "$repo_root/PINS" | LC_ALL=C sort
  printf 'build-kernel.sh %s\n' "$(sha < "$repo_root/kernel/build-kernel.sh")"
  for f in "$repo_root"/kernel/keys/*; do
    printf 'keys/%s %s\n' "$(basename "$f")" "$(sha < "$f")"
  done
} | sha | cut -c1-16
