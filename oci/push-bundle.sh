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
#   ghcr.io/brig-sh/boot-assets:<version>-<os>-<arch>   immutable, enforced
#   ghcr.io/brig-sh/boot-assets:<os>-<arch>             moving, tracks latest
#
# "immutable, enforced" and not merely "immutable": this script now refuses to
# push a version tag that already exists. Bump VERSION, or say ALLOW_OVERWRITE=1
# and mean it.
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
#      ALLOW_OVERWRITE=1  replace an existing :<version>-<os>-<arch> tag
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

command -v oras >/dev/null || { echo "ERROR: oras is required" >&2; exit 1; }
# Checked here rather than where they are used, because both are needed *after*
# the push: a missing tool would otherwise leave a bundle published, unsigned
# and unrecorded, which is the one state worse than not having pushed at all.
command -v jq >/dev/null || { echo "ERROR: jq is required to resolve the pushed digest" >&2; exit 1; }
if [ "${COSIGN_SIGN:-0}" = "1" ]; then
  command -v cosign >/dev/null || { echo "ERROR: cosign is required when COSIGN_SIGN=1" >&2; exit 1; }
fi

cd "$dist"
for f in "$kernel_file" container-initrd KVER; do
  [ -s "$f" ] || { echo "ERROR: $dist/$f is missing or empty" >&2; exit 1; }
done

# A description of what is in here, so a fetched bundle can be traced back to
# the exact sources without consulting the registry's own metadata.
cat > bundle.json <<EOF
{
  "schemaVersion": 1,
  "platform": "$platform",
  "version": "$version",
  "kernel": { "file": "$kernel_file", "version": "$(cat KVER)" },
  "sources": {
    "urunc": { "repo": "$URUNC_REPO", "ref": "$URUNC_REF" }
  }
}
EOF

ref="$REGISTRY/$REPO"

# Refuse to republish a version tag that already exists.
#
# :$version-$platform is documented as immutable and consumers are told to pin
# it, but nothing enforced that -- a second dispatch at the same VERSION simply
# moved it, and the bundle someone pinned last week silently became a different
# bundle with a valid signature over its new contents. Bumping VERSION is the
# normal answer; ALLOW_OVERWRITE=1 is the escape hatch for the case where the
# previous push half-failed and you genuinely mean to replace it.
#
# A registry that is unreachable or refuses auth looks the same as an absent
# tag here. That is acceptable only because the push immediately after would
# fail for the same reason: this can wave through an overwrite it should have
# caught, but it cannot cause one on its own.
if [ "${ALLOW_OVERWRITE:-0}" != "1" ] &&
   oras manifest fetch "$ref:$version-$platform" --descriptor >/dev/null 2>&1; then
  echo "ERROR: $ref:$version-$platform already exists." >&2
  echo "       That tag is immutable by contract -- consumers pin it. Bump VERSION," >&2
  echo "       or re-run with ALLOW_OVERWRITE=1 if you really mean to replace it." >&2
  exit 1
fi

echo ">> pushing $ref:$version-$platform (and :$platform)"
oras push \
  "$ref:$version-$platform,$platform" \
  --artifact-type "$ARTIFACT_TYPE" \
  --annotation "org.opencontainers.image.source=https://github.com/brig-sh/boot-assets" \
  --annotation "org.opencontainers.image.version=$version" \
  --annotation "sh.brig.hull-assets.platform=$platform" \
  --annotation "sh.brig.hull-assets.kernel-version=$(cat KVER)" \
  --annotation "sh.brig.hull-assets.urunc-ref=$URUNC_REF" \
  "$kernel_file:application/vnd.nofire.hull-assets.kernel" \
  "container-initrd:application/vnd.nofire.hull-assets.initrd" \
  "bundle.json:application/json" \
  "KVER:text/plain"

# Resolve what we just pushed, by digest.
#
# Resolved through :$version-$platform, the tag the overwrite guard above just
# established is ours, and never through :$platform. :$platform is a moving
# tag by design -- it tracks the latest release -- so a concurrent publish can
# move it between the push and this line, and we would then sign a bundle this
# run did not produce. The two tags carry the same manifest at the instant of
# the push and stop being interchangeable immediately afterwards.
#
# The digest itself is what everything downstream uses: it is the only durable
# name for this bundle, it is what a signature has to be made over, and it is
# what a consumer records so that a later fetch of the same tag can be told
# apart from this one.
digest="$(oras manifest fetch "$ref:$version-$platform" --descriptor | jq -r .digest)"
if [ -z "$digest" ] || [ "$digest" = "null" ]; then
  echo "ERROR: could not resolve the digest of $ref:$version-$platform after pushing it" >&2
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
echo "$platform $ref@$digest" >> pushed-digests.txt

echo ">> OK. $ref:$version-$platform ($digest)"
