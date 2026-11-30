#!/usr/bin/env bash
#
# Build urunit, the static C binary the container-boot initrd is made of: the
# early init, the PID 1 supervisor and the exec agent, for a Linux guest.
#
# It is built with musl in an Alpine container, statically linked: as PID 1 in a
# guest whose rootfs is the customer's image, it cannot depend on a loader or a
# libc being present. That is the same recipe as urunit's own Dockerfile, run
# for the target platform so the host compiler builds natively.
#
# Usage: ./build-urunit.sh <arm64|x86_64> [OUT_FILE]
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/.." && pwd)"
# shellcheck source=/dev/null
. "$repo_root/PINS"

arch="${1:-}"
case "$arch" in
  arm64|aarch64) arch=arm64;  docker_platform=linux/arm64 ;;
  x86_64|amd64)  arch=x86_64; docker_platform=linux/amd64 ;;
  *) echo "usage: $0 <arm64|x86_64> [OUT_FILE]" >&2; exit 1 ;;
esac
out="${2:-$repo_root/dist/$arch/urunit}"
case "$out" in /*) ;; *) out="$PWD/$out" ;; esac

command -v docker >/dev/null || { echo "ERROR: docker is required" >&2; exit 1; }
command -v git >/dev/null || { echo "ERROR: git is required" >&2; exit 1; }

src="${URUNIT_SRC_DIR:-}"
if [ -z "$src" ]; then
  src="$(mktemp -d)"
  trap 'rm -rf "$src"' EXIT
  git -C "$src" init -q
  git -C "$src" remote add origin "$URUNIT_REPO"
  git -C "$src" fetch -q --depth 1 origin "$URUNIT_REF"
  git -C "$src" checkout -q FETCH_HEAD
fi

got="$(git -C "$src" rev-parse HEAD)"
if [ "$got" != "$URUNIT_REF" ]; then
  echo "ERROR: urunit source is at $got, PINS says $URUNIT_REF" >&2
  exit 1
fi

mkdir -p "$(dirname "$out")"
stage="$(mktemp -d)"
echo ">> building urunit for $docker_platform from urunit@${URUNIT_REF:0:12}"
docker run --rm --platform "$docker_platform" \
  -v "$src":/src:ro -v "$stage":/out \
  alpine:3.21 sh -euxc '
    apk add --no-cache build-base linux-headers >/dev/null
    cp -a /src /build
    cd /build
    make static
    cp dist/urunit_static /out/urunit
  '

install -m0755 "$stage/urunit" "$out"
rm -rf "$stage"

[ -s "$out" ] || { echo "ERROR: urunit build produced an empty file" >&2; exit 1; }
if command -v file >/dev/null && file -b "$out" | grep -qi "dynamically linked"; then
  echo "ERROR: urunit is dynamically linked; it must be static" >&2
  exit 1
fi

echo ">> OK. $out"
ls -l "$out"
