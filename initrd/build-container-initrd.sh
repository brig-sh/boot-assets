#!/usr/bin/env bash
#
# Build the generic container-boot initrd.
#
# This is the piece that lets an ordinary OCI image boot as a microVM without
# being rebuilt: the kernel is handed this initrd as rdinit, urunit runs from it
# as the early init, and the last thing it does is switch to the image's root
# and run the image's own command as its child. The image itself is never
# touched, which is why the runtime takes the kernel and initrd as host paths
# from an annotation and refuses to read them out of image metadata.
#
# The initrd is one static C binary, urunit, in every role, the layout of
# packaging/container-initrd/build-container-initrd.sh in urunc-dev/urunc at
# URUNC_REF. urunit picks the role from the name it runs under:
#
#   /urunit        the PID 1 supervisor of the application
#   /init          symlink: the early init of a Linux container boot
#   /vz-init       symlink: the early init hull boots on macOS (rdinit=/vz-init);
#                  it takes the root from the virtiofs tag rootfs, or from the
#                  read-only and writable disks the /urunc-rootfs-* markers name
#   /urunit-agent  symlink: the exec agent, for a runtime that starts it by name
#   /dev /newroot /proc /run /sys   mountpoints
#
# Both early inits copy the binary into the new root, so the agent and the
# supervisor run from there after the root switch. There is no shell, no
# BusyBox and no second binary: the scripts and the Go agent this replaces are
# all in urunit now.
#
# Two outputs:
#   $PAYLOAD/       urunit and its links, the payload directory
#   $INITRD         the complete, self-contained cpio(newc) boot initrd. This
#                   is the file that goes in the bundle and that hull points
#                   com.urunc.unikernel.bootInitrd at.
#
# $INITRD is left UNCOMPRESSED on purpose. hull appends the container's argv,
# environment and network identity to a private copy of it at run time
# (AddFileToInitrd), and concatenated cpio archives only work because the kernel
# initramfs loader walks them in sequence. A gzipped initrd would take the
# append silently and boot without the appended files.
#
# Usage: ./build-container-initrd.sh <arm64|x86_64> [INITRD_OUT] [PAYLOAD_DIR]
#
# URUNIT names a prebuilt static Linux urunit; without it urunit is built from
# the pinned source by ../urunit/build-urunit.sh.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/.." && pwd)"

arch="${1:-}"
case "$arch" in
  arm64|aarch64) arch=arm64 ;;
  x86_64|amd64)  arch=x86_64 ;;
  *) echo "usage: $0 <arm64|x86_64> [INITRD_OUT] [PAYLOAD_DIR]" >&2; exit 1 ;;
esac
INITRD="${2:-$repo_root/dist/$arch/container-initrd}"
PAYLOAD="${3:-$repo_root/dist/$arch/payload}"
# Absolute, so that a caller passing relative paths (the workflows do) still
# gets its output where it asked, whatever any step here cds into.
case "$INITRD"  in /*) ;; *) INITRD="$PWD/$INITRD" ;; esac
case "$PAYLOAD" in /*) ;; *) PAYLOAD="$PWD/$PAYLOAD" ;; esac

command -v cpio >/dev/null || { echo "ERROR: cpio required (apt-get install -y cpio)" >&2; exit 1; }

# urunit runs in the guest, so it has to be built for the guest architecture,
# and nothing else in this build would notice if it were not. 0.1.1 shipped an
# x86-64 binary in the arm64 bundle, and the symptom was not a build failure
# but a kernel panic on the customer's machine: PID 1 never starts, and the
# guest dies with "No working init found". Cheap to check here, expensive to
# discover there.
case "$arch" in
  arm64)  want_elf_machine=b700 ;;  # EM_AARCH64 (183), little-endian
  x86_64) want_elf_machine=3e00 ;;  # EM_X86_64  (62),  little-endian
esac

# e_machine is a 2-byte little-endian field at offset 0x12 of the ELF header.
# od rather than file(1): file is not installed on every runner, and a missing
# tool must not degrade into "skip the check".
elf_bytes_at() { od -An -t x1 -j "$2" -N "$3" "$1" 2>/dev/null | tr -d ' \n'; }

check_guest_elf() {
  local f="$1" label="$2" magic got
  [ -s "$f" ] || { echo "ERROR: $label is missing or empty: $f" >&2; exit 1; }
  magic="$(elf_bytes_at "$f" 0 4)"
  if [ "$magic" != "7f454c46" ]; then
    echo "ERROR: $label is not an ELF binary: $f" >&2
    echo "       The guest cannot run it, whatever it is." >&2
    exit 1
  fi
  got="$(elf_bytes_at "$f" 18 2)"
  if [ "$got" != "$want_elf_machine" ]; then
    echo "ERROR: $label is built for the wrong architecture" >&2
    echo "         file:     $f" >&2
    echo "         building: $arch (e_machine $want_elf_machine)" >&2
    echo "         found:    e_machine ${got:-unreadable}" >&2
    echo "       This would boot into a kernel panic rather than fail here." >&2
    exit 1
  fi
}

# The links urunit answers to, besides its own name.
links="init vz-init urunit-agent"

# ---- 1. stage the payload directory ----
rm -rf "$PAYLOAD"
mkdir -p "$PAYLOAD" "$(dirname "$INITRD")"
if [ -n "${URUNIT:-}" ]; then
  [ -s "$URUNIT" ] || { echo "ERROR: URUNIT is missing or empty: $URUNIT" >&2; exit 1; }
  install -m0755 "$URUNIT" "$PAYLOAD/urunit"
else
  "$repo_root/urunit/build-urunit.sh" "$arch" "$PAYLOAD/urunit"
fi
check_guest_elf "$PAYLOAD/urunit" urunit
for l in $links; do
  ln -s urunit "$PAYLOAD/$l"
done

# ---- 2. assemble the complete, uncompressed boot initrd ----
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cp -a "$PAYLOAD/." "$stage/"
mkdir -p "$stage/dev" "$stage/newroot" "$stage/proc" "$stage/run" "$stage/sys"

# Sorted, so the same inputs give the same archive: the bundle digest should
# change when urunit changes and not when the filesystem felt like returning
# readdir in a different order. Owned by root, since that is who the guest's
# init is, not whoever ran the build.
archive="$(mktemp)"
( cd "$stage" && find . -mindepth 1 -print | LC_ALL=C sort | cpio -o -H newc -R 0:0 2>/dev/null ) > "$archive"
install -m0644 "$archive" "$INITRD"
rm -f "$archive"

case "$(uname -s)" in
  Darwin) initrd_size="$(stat -f%z "$INITRD")" ;;
  *)      initrd_size="$(stat -c%s "$INITRD")" ;;
esac

# Guard the invariant the append path depends on. A cpio newc archive begins
# with the ASCII magic "070701", so asserting that positively proves both that
# the file is the format the runtime appends to and that nobody compressed it
# -- a gzipped initrd would take AddFileToInitrd's append into a void.
magic="$(head -c6 "$INITRD")"
if [ "$magic" != "070701" ]; then
  echo "ERROR: $INITRD does not start with the cpio newc magic (got '$magic');" >&2
  echo "       it must stay an uncompressed newc archive for the runtime to append to it" >&2
  exit 1
fi

# And that urunit and every link made it in, the links pointing at urunit.
# `-itv` rather than a bare `-t`, and the leading "./" stripped, because GNU
# and BSD cpio disagree on both: a bare `-t` lists nothing under GNU cpio.
listing="$(cpio -itv < "$INITRD" 2>/dev/null | sed 's|\./||g')"
[ -n "$listing" ] || { echo "ERROR: could not list $INITRD" >&2; exit 1; }
printf '%s\n' "$listing" | grep -Eq '^-.* urunit$' || {
  echo "ERROR: urunit is missing from $INITRD, or is not a regular file" >&2; exit 1; }
for l in $links; do
  printf '%s\n' "$listing" | grep -Eq "^l.* $l -> urunit\$" || {
    echo "ERROR: $l is missing from $INITRD, or is not a link to urunit" >&2; exit 1; }
done

echo "== container-boot payload: $PAYLOAD =="; ls -la "$PAYLOAD"
echo "== container initrd:       $INITRD ($initrd_size bytes, cpio newc, uncompressed) =="
