#!/usr/bin/env bash
#
# Push one platform's boot assets to the registry as an OCI artifact.
#
# One artifact per host platform, tagged by that platform, rather than one
# multi-platform index. An index would be tidier to consume, but `oras manifest
# index create` takes the platform for each child descriptor from the child's
# config blob, and an OCI artifact has an empty config -- so the descriptors
# come out without platform and a platform-matching client resolves nothing. An
# explicit tag per platform costs the consumer one string concatenation and
# fails loudly instead of silently.
#
#   ghcr.io/brig-sh/boot-assets:<version>-<commit>-<os>-<arch>  immutable, one per commit
#   ghcr.io/brig-sh/boot-assets:<version>-<os>-<arch>           immutable, the first
#                                                               commit at that version
#   ghcr.io/brig-sh/boot-assets:<os>-<arch>                     moving, tracks latest
#
# A flavor other than the default carries another kernel profile with the same
# initrd, under the same three tags with -<flavor> appended:
# <os>-<arch>-nested and so on.
#
# Every merge to main publishes, so a run that finds its commit's tag already
# there has nothing to do and stops; and the version tag is set once, by the
# first commit at that VERSION, and never moved. ALLOW_OVERWRITE=1 replaces the
# commit's tag and moves the version tag; say it only when you mean it.
#
# darwin-arm64 and linux-arm64 carry the same bytes today: the guest is Linux on
# both, and the kernel enables the PCI and MMIO virtio transports so one build
# serves Vz, hvi and QEMU. They are separate tags so the two can diverge later
# without changing what any consumer asks for.
#
# The layers are the individual files, each carrying its own
# org.opencontainers.image.title, so a consumer extracts by name and never has
# to unpack a tar to find out what it got.
#
# The bundle is exactly what booting needs: a kernel and an initrd. It
# deliberately does NOT carry urunit as its own layer, even though it is
# essential -- it is already inside container-initrd, which is where the guest
# picks it up from. Shipping a second copy alongside would create two
# artifacts that must agree, with only the initrd's copy actually booting, so a
# fix applied to the loose one would look right and do nothing.
#
# Usage: ./push-bundle.sh <os>-<arch> <dist-dir> [VERSION]
#   e.g. ./push-bundle.sh darwin-arm64 dist/arm64 v0.1.0
#
# Env: COSIGN_SIGN=1      sign the pushed digest (keyless)
#      FLAVOR             empty for the default bundle (the minimal kernel),
#                         or nested (the nested kernel)
#      ALLOW_OVERWRITE=1  replace the commit's tag and move the version tag
#      KERNEL_DIGEST, KERNEL_REF, KERNEL_INPUTS
#                         the published kernel the bundle carries, recorded in
#                         bundle.json (set by build-assets.yml)
#      KERNEL_SOURCE      required: the kernel's corresponding source,
#                         <registry>/<repo>@<digest>, from the kernel's
#                         sh.brig.hull-kernel.source annotation. The kernel is
#                         GPL-2.0-only and the bundle distributes it, so a
#                         bundle that cannot say where its source is does not
#                         get published. `make push KERNEL_SOURCE=...` passes it.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/.." && pwd)"
# shellcheck source=/dev/null
. "$repo_root/PINS"

REGISTRY="${REGISTRY:-ghcr.io/brig-sh}"
REPO="${REPO:-boot-assets}"
ARTIFACT_TYPE="application/vnd.nofire.hull-assets.v1"

platform="${1:-}"
dist="${2:-}"
version="${3:-$(cat "$repo_root/VERSION" 2>/dev/null || echo 0.0.0)}"
if [ -z "$platform" ] || [ -z "$dist" ]; then
  echo "usage: $0 <os>-<arch> <dist-dir> [VERSION]" >&2
  exit 1
fi

case "$platform" in
  darwin-arm64|linux-arm64) kernel_file=Image ;;
  linux-amd64)              kernel_file=bzImage ;;
  *) echo "ERROR: unknown platform '$platform' (want: darwin-arm64|linux-arm64|linux-amd64)" >&2; exit 1 ;;
esac
FLAVOR="${FLAVOR:-}"
case "$FLAVOR" in
  "")     flavor=default; suffix= ;;
  nested) flavor=nested; suffix=-nested ;;
  *) echo "ERROR: unknown FLAVOR '$FLAVOR' (want: empty or nested)" >&2; exit 1 ;;
esac

command -v oras >/dev/null || { echo "ERROR: oras is required" >&2; exit 1; }
# Checked here rather than where they are used, because both are needed *after*
# the push: a missing tool would otherwise leave a bundle published, unsigned
# and unrecorded, which is the one state worse than not having pushed at all.
command -v jq >/dev/null || { echo "ERROR: jq is required to resolve the pushed digest" >&2; exit 1; }
if [ "${COSIGN_SIGN:-0}" = "1" ]; then
  command -v cosign >/dev/null || { echo "ERROR: cosign is required when COSIGN_SIGN=1" >&2; exit 1; }
fi
KERNEL_SOURCE="${KERNEL_SOURCE:-}"

commit="${GITHUB_SHA:-$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || echo unknown)}"
short="${commit:0:7}"

cd "$dist"
for f in "$kernel_file" container-initrd KVER; do
  [ -s "$f" ] || { echo "ERROR: $dist/$f is missing or empty" >&2; exit 1; }
done

ref="$REGISTRY/$REPO"

# One immutable tag per commit. A run that finds it already there has nothing
# to do: the same commit was published, by an earlier run or by the other
# trigger (a push to main and the kernel publish it waits for both start this).
#
# A registry that is unreachable or refuses auth looks the same as an absent
# tag here. That is acceptable only because the push immediately after would
# fail for the same reason.
commit_tag="$version-$short-$platform$suffix"
if [ "${ALLOW_OVERWRITE:-0}" != "1" ] &&
   oras manifest fetch "$ref:$commit_tag" --descriptor >/dev/null 2>&1; then
  echo ">> $ref:$commit_tag is already published, nothing to do"
  exit 0
fi
if ! [[ "$KERNEL_SOURCE" =~ ^[^@[:space:]]+/[^@[:space:]]+@sha256:[0-9a-f]{64}$ ]]; then
  echo "ERROR: KERNEL_SOURCE is '$KERNEL_SOURCE', want <registry>/<repo>@sha256:<64 hex>." >&2
  echo "       The kernel is GPL-2.0-only. Name the source artifact build-kernel.yml published" >&2
  echo "       with it, as in its sh.brig.hull-kernel.source annotation (see README, License)." >&2
  exit 1
fi

# A description of what is in here, so a fetched bundle can be traced back to
# the exact sources without consulting the registry's own metadata. Written
# only now, so a run that stops above leaves the last one in place.
#
# capabilities names the guest features this initrd's urunit has, which hull
# checks before it relies on one. "rlimits": urunit sets the RLIMIT records of
# urunit.conf (NOFireAI/urunit#4), which hull run --ulimit writes.
cat > bundle.json <<EOF
{
  "schemaVersion": 1,
  "platform": "$platform",
  "flavor": "$flavor",
  "version": "$version",
  "commit": "$commit",
  "kernel": {
    "file": "$kernel_file",
    "version": "$(cat KVER)",
    "ref": "${KERNEL_REF:-}",
    "digest": "${KERNEL_DIGEST:-}",
    "inputs": "${KERNEL_INPUTS:-}",
    "license": "GPL-2.0-only",
    "source": "$KERNEL_SOURCE"
  },
  "capabilities": ["rlimits"],
  "sources": {
    "urunc": { "repo": "$URUNC_REPO", "ref": "$URUNC_REF" }
  }
}
EOF

# The version tag names the first commit at that VERSION and never moves, so
# a consumer pinning it keeps the bundle it pinned.
tags="$commit_tag,$platform$suffix"
if [ "${ALLOW_OVERWRITE:-0}" = "1" ] ||
   ! oras manifest fetch "$ref:$version-$platform$suffix" --descriptor >/dev/null 2>&1; then
  tags="$tags,$version-$platform$suffix"
fi

echo ">> pushing $ref:{${tags}}"
oras push \
  "$ref:$tags" \
  --artifact-type "$ARTIFACT_TYPE" \
  --annotation "org.opencontainers.image.source=https://github.com/brig-sh/boot-assets" \
  --annotation "org.opencontainers.image.version=$version" \
  --annotation "org.opencontainers.image.revision=$commit" \
  --annotation "org.opencontainers.image.licenses=GPL-2.0-only AND Apache-2.0 AND MIT" \
  --annotation "sh.brig.hull-assets.kernel-digest=${KERNEL_DIGEST:-}" \
  --annotation "sh.brig.hull-assets.kernel-source=$KERNEL_SOURCE" \
  --annotation "sh.brig.hull-assets.platform=$platform" \
  --annotation "sh.brig.hull-assets.flavor=$flavor" \
  --annotation "sh.brig.hull-assets.kernel-version=$(cat KVER)" \
  --annotation "sh.brig.hull-assets.urunc-ref=$URUNC_REF" \
  "$kernel_file:application/vnd.nofire.hull-assets.kernel" \
  "container-initrd:application/vnd.nofire.hull-assets.initrd" \
  "bundle.json:application/json" \
  "KVER:text/plain"

# Resolve what we just pushed, by digest.
#
# Resolved through :$commit_tag, the tag the guard above just established is
# ours, and never through :$platform. :$platform is a moving
# tag by design -- it tracks the latest release -- so a concurrent publish can
# move it between the push and this line, and we would then sign a bundle this
# run did not produce. The two tags carry the same manifest at the instant of
# the push and stop being interchangeable immediately afterwards.
#
# The digest itself is what everything downstream uses: it is the only durable
# name for this bundle, it is what a signature has to be made over, and it is
# what a consumer records so that a later fetch of the same tag can be told
# apart from this one.
digest="$(oras manifest fetch "$ref:$commit_tag" --descriptor | jq -r .digest)"
if [ -z "$digest" ] || [ "$digest" = "null" ]; then
  echo "ERROR: could not resolve the digest of $ref:$commit_tag after pushing it" >&2
  exit 1
fi

# Sign the bundle, keyless, over the digest.
#
# This is the half the consumer cannot supply for itself. hull hashes the assets
# it cached so it can tell that nothing rewrote them since, but only a signature
# made here establishes that what arrived was published by this workflow in the
# first place -- which matters more for a kernel than for the rootfs above it,
# and the rootfs has been signed for some time.
#
# Anchored the same way community-images anchors its guest images: the identity
# is the workflow file on this repository, and the issuer is GitHub's OIDC
# provider, so a signature from any other workflow -- or any fork -- fails.
if [ "${COSIGN_SIGN:-0}" = "1" ]; then
  echo ">> signing $ref@$digest"
  cosign sign --yes "$ref@$digest"
fi

# Recorded only now, after the signature exists.
#
# This list is what the workflow's verify step reads back, so appending to it
# before signing meant a cosign failure of any kind other than "cosign is not
# installed" left a bundle published, listed as done, and unsigned -- with
# `set -e` taking the job down after the record was already written. Published
# and unsigned is the exact state the tool checks at the top of this script
# exist to prevent, so the record has to be the last thing that happens.
#
# Relative on purpose: this script cd'd into $dist above, so naming $dist
# again would look for it one level deeper than it is.
echo "$platform$suffix $ref@$digest" >> pushed-digests.txt

echo ">> OK. $ref:$commit_tag ($digest)"
