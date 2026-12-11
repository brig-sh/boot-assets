#!/usr/bin/env bash
#
# Assert that the guest-component pins still name the same commits, or report
# which consumer has not followed boot-assets yet.
#
# urunc is pinned in two places:
#
#   boot-assets/PINS            URUNC_REF -- the container-initrd layout and
#                               the urunit.conf format the signed boot bundle
#                               is built for.
#   hull/internal/urunckeys/go.mod
#                               the urunc the brig-standalone-linux bundle
#                               ships, which writes urunit.conf and appends it
#                               to this initrd on Linux.
#
# urunit is pinned in three:
#
#   boot-assets/PINS            URUNIT_REF -- the initrd's init and agent.
#   community-images/images/agent.mk
#                               URUNIT_REF -- the same binary in every signed
#                               guest image.
#   urunc packaging/container-initrd/urunit.pin, at URUNC_REF
#                               the urunit that urunc is tested with.
#
# hull's root go.mod and community-images' agent.mk pinned urunc too, before
# hull took the guest side it needs on macOS into its own code and the guest
# images moved to urunit as the exec agent. While either file still names a
# urunc, it is compared the same way, as a consumer that may lag; once it
# names none, there is nothing to compare.
#
# A signature does not help here. All of these artifacts can be signed,
# verified and mutually incompatible at the same time; provenance says who
# built a thing, never that it agrees with the thing next to it.
#
# Sources default to the public GitHub copies and can be pointed at local
# checkouts instead:
#
#   HULL_GO_MOD=/path/to/hull/internal/urunckeys/go.mod \
#   HULL_ROOT_GO_MOD=/path/to/hull/go.mod \
#   AGENT_MK=/path/to/community-images/images/agent.mk \
#     ./ci/check-pin-coherence.sh
#
# A source that cannot be read is a failure, never a skip -- a check that
# quietly passes when it could not look is worse than no check.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/.." && pwd)"

PINS_FILE="${PINS_FILE:-$repo_root/PINS}"
# The contents API rather than raw.githubusercontent.com: it takes a token, so
# it keeps working if either repo goes private, and its
# authenticated rate limit is one a CI job cannot walk into by accident.
HULL_GO_MOD="${HULL_GO_MOD:-https://api.github.com/repos/brig-sh/hull/contents/internal/urunckeys/go.mod?ref=main}"
HULL_ROOT_GO_MOD="${HULL_ROOT_GO_MOD:-https://api.github.com/repos/brig-sh/hull/contents/go.mod?ref=main}"
AGENT_MK="${AGENT_MK:-https://api.github.com/repos/brig-sh/community-images/contents/images/agent.mk?ref=main}"

# The module path hull replaces urunc with, and the repo PINS names. Checked
# as well as the commit: a commit that agrees on a repo that does not contain
# it is not agreement. The brig line lives on the brig branch of
# NOFireAI/urunc_fork, which keeps the module path github.com/urunc-dev/urunc,
# so hull takes it through a replace directive.
WANT_REPO_SLUG="NOFireAI/urunc_fork"

# boot-assets publishes first and the consumers follow it: a release moves
# PINS, and hull and community-images move to the same commits once it is
# published. So the check fails on what is wrong here -- a malformed pin, or a
# urunit that urunc's own urunit.pin does not name -- and reports a consumer
# that has not followed yet without failing on it. COHERENCE_STRICT=1 fails on
# that too, for a consumer that checks itself against the published pins.
fail=0
lagged=0
note() { printf '   %s\n' "$*"; }
bad()  { printf '!! %s\n' "$*" >&2; fail=1; }
lag()  {
  if [ "${COHERENCE_STRICT:-0}" = 1 ]; then
    bad "$@"
  else
    printf '~~ %s\n' "$*" >&2
    lagged=1
  fi
}

# Read a source that is either a local path or a URL. bash 3.2, so the header
# list is a plain array guarded for the empty case under `set -u`.
read_source() {
  _hdr=()
  case "$1" in
    http://*|https://*)
      case "$1" in
        https://api.github.com/*)
          _hdr=( -H "Accept: application/vnd.github.raw" )
          if [ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]; then
            _hdr=( "${_hdr[@]}" -H "Authorization: Bearer ${GH_TOKEN:-${GITHUB_TOKEN:-}}" )
          fi
          ;;
      esac
      curl -fsSL --retry 3 --retry-delay 2 ${_hdr[@]+"${_hdr[@]}"} "$1" || {
        echo "!! could not fetch $1" >&2
        exit 2
      }
      ;;
    *)
      [ -r "$1" ] || { echo "!! cannot read $1" >&2; exit 2; }
      cat "$1"
      ;;
  esac
}

# ---- 1. boot-assets/PINS: the full 40-hex commit ----
[ -r "$PINS_FILE" ] || { echo "!! cannot read $PINS_FILE" >&2; exit 2; }
pins_ref="$(sed -n 's/^URUNC_REF=\([^ #]*\).*/\1/p' "$PINS_FILE" | head -1)"
pins_repo="$(sed -n 's/^URUNC_REPO=\([^ #]*\).*/\1/p' "$PINS_FILE" | head -1)"
case "$pins_ref" in
  ????????????????????????????????????????)
    case "$pins_ref" in
      *[!0-9a-f]*) bad "PINS URUNC_REF is not a hex commit: '$pins_ref'" ;;
    esac
    ;;
  *) bad "PINS URUNC_REF is not a full 40-character commit: '$pins_ref'" ;;
esac
[ "$fail" = 0 ] || exit 1
short="$(printf '%s' "$pins_ref" | cut -c1-12)"
note "boot-assets/PINS           $pins_ref  ($pins_repo)"

# ---- 2. hull/internal/urunckeys/go.mod: the pseudo-version ----
#
# v0.8.1-0.20260907203506-f02da0c7e57a -- the trailing field is the commit,
# abbreviated to 12 characters, which is all go.mod ever records. Compared as a
# prefix of the full commit above for that reason, not for convenience.
#
# A replace directive wins if there is one, because that is what the build
# resolves; otherwise the require line. Both shapes yield "<module> <version>".
go_mod="$(read_source "$HULL_GO_MOD")"
go_line="$(printf '%s\n' "$go_mod" |
  sed -n 's|^[[:space:]]*replace[[:space:]]\{1,\}github.com/urunc-dev/urunc[[:space:]]*=>[[:space:]]*\(.*\)$|\1|p' |
  head -1)"
if [ -z "$go_line" ]; then
  go_line="$(printf '%s\n' "$go_mod" |
    sed -n 's|^[[:space:]]*\(github.com/urunc-dev/urunc[[:space:]]\{1,\}v[^[:space:]]*\).*$|\1|p' |
    head -1)"
fi
if [ -z "$go_line" ]; then
  bad "hull urunckeys/go.mod neither requires nor replaces github.com/urunc-dev/urunc"
else
  go_module="$(printf '%s' "$go_line" | awk '{print $1}')"
  go_version="$(printf '%s' "$go_line" | awk '{print $2}')"
  go_short="${go_version##*-}"
  # Anchored on the host, not just the tail. `*"$WANT_REPO_SLUG"` is an
  # unbounded suffix glob, so github.com/evilnofireai/urunc_fork satisfied it --
  # as does any organisation whose name happens to end in the right letters, and
  # registering one of those costs nothing. Checked against the exact module
  # path instead.
  case "$go_module" in
    "github.com/$WANT_REPO_SLUG") : ;;
    *) lag "hull urunckeys/go.mod takes urunc from '$go_module', not github.com/$WANT_REPO_SLUG" ;;
  esac
  case "$go_short" in
    ????????????)
      case "$go_short" in
        *[!0-9a-f]*) bad "hull urunckeys/go.mod version '$go_version' has no commit suffix" ;;
      esac
      ;;
    *) bad "hull urunckeys/go.mod pins '$go_version', which is not a pseudo-version with a commit" ;;
  esac
  note "hull urunckeys/go.mod      $go_version  ($go_module)"
  if [ "$go_short" != "$short" ]; then
    lag "hull urunckeys/go.mod is on $go_short, boot-assets/PINS is on $short"
  fi
fi

# ---- 2b. the urunc pins that are going away: hull's root go.mod, agent.mk ----
root_mod="$(read_source "$HULL_ROOT_GO_MOD")"
root_line="$(printf '%s\n' "$root_mod" |
  sed -n 's|^[[:space:]]*replace[[:space:]]\{1,\}github.com/urunc-dev/urunc[[:space:]]*=>[[:space:]]*\(.*\)$|\1|p' |
  head -1)"
if [ -n "$root_line" ]; then
  root_version="$(printf '%s' "$root_line" | awk '{print $2}')"
  note "hull go.mod                $root_version"
  if [ "${root_version##*-}" != "$short" ]; then
    lag "hull go.mod is on ${root_version##*-}, boot-assets/PINS is on $short"
  fi
fi
agent_mk="$(read_source "$AGENT_MK")"
mk_urunc="$(printf '%s\n' "$agent_mk" |
  sed -n 's/^URUNC_REF[[:space:]]*?\{0,1\}=[[:space:]]*\([^ #]*\).*/\1/p' | head -1)"
if [ -n "$mk_urunc" ]; then
  mk_urunc_repo="$(printf '%s\n' "$agent_mk" |
    sed -n 's/^URUNC_REPO[[:space:]]*?\{0,1\}=[[:space:]]*\([^ #]*\).*/\1/p' | head -1)"
  note "community-images/agent.mk  $mk_urunc  (urunc, $mk_urunc_repo)"
  case "$mk_urunc" in
    *[!0-9a-f]*) lag "agent.mk URUNC_REF is not a commit: '$mk_urunc'" ;;
    ????????????????????????????????????????) : ;;
    *) lag "agent.mk URUNC_REF is not a full 40-character commit: '$mk_urunc'" ;;
  esac
  case "${mk_urunc_repo#https://}" in
    "github.com/$WANT_REPO_SLUG"|"github.com/$WANT_REPO_SLUG.git") : ;;
    *) lag "agent.mk takes urunc from '$mk_urunc_repo', not github.com/$WANT_REPO_SLUG" ;;
  esac
  if [ "$mk_urunc" != "$pins_ref" ]; then
    lag "agent.mk is on $(printf '%s' "$mk_urunc" | cut -c1-12), boot-assets/PINS is on $short"
  fi
fi

# ---- 3. urunit: PINS and agent.mk ----
#
# urunit is the guest's init and exec agent. community-images compiles it into
# every published image, and boot-assets builds it into the initrd. If the two
# drift, the guest that boots is not the guest that was tested.
pins_urunit="$(sed -n 's/^URUNIT_REF=\([^ #]*\).*/\1/p' "$PINS_FILE" | head -1)"
mk_urunit="$(printf '%s\n' "$agent_mk" |
  sed -n 's/^URUNIT_REF[[:space:]]*?\{0,1\}=[[:space:]]*\([^ #]*\).*/\1/p' | head -1)"

if [ -z "$pins_urunit" ]; then
  bad "boot-assets/PINS has no URUNIT_REF"
else
  note "PINS                       $pins_urunit  (urunit)"
  case "$pins_urunit" in
    ????????????????????????????????????????)
      case "$pins_urunit" in
        *[!0-9a-f]*) bad "PINS URUNIT_REF is not a hex commit: '$pins_urunit'" ;;
      esac
      ;;
    *) bad "PINS URUNIT_REF is not a full 40-character commit: '$pins_urunit'" ;;
  esac
fi

# URUNIT_REPO was read on both sides and never compared, so the two could agree
# on a commit while cloning it from different repositories -- and a commit is
# only meaningful relative to the repository that contains it.
pins_urunit_repo="$(sed -n 's/^URUNIT_REPO=\([^ #]*\).*/\1/p' "$PINS_FILE" | head -1)"
mk_urunit_repo="$(printf '%s\n' "$agent_mk" |
  sed -n 's/^URUNIT_REPO[[:space:]]*?\{0,1\}=[[:space:]]*\([^ #]*\).*/\1/p' | head -1)"
norm_repo() { printf '%s' "${1#https://}"; }
if [ -n "$pins_urunit_repo" ] || [ -n "$mk_urunit_repo" ]; then
  if [ "$(norm_repo "$pins_urunit_repo")" != "$(norm_repo "$mk_urunit_repo")" ]; then
    lag "urunit is cloned from '$pins_urunit_repo' by PINS and '$mk_urunit_repo' by agent.mk"
  fi
fi

if [ -z "$mk_urunit" ]; then
  bad "community-images/images/agent.mk has no URUNIT_REF"
else
  note "community-images/agent.mk  $mk_urunit  (urunit)"
  case "$mk_urunit" in
    ????????????????????????????????????????)
      case "$mk_urunit" in
        *[!0-9a-f]*) bad "agent.mk URUNIT_REF is not a hex commit: '$mk_urunit'" ;;
      esac
      ;;
    *)
      bad "agent.mk URUNIT_REF is '$mk_urunit', not a commit. A branch floats: two"
      bad "  builds of the same commit of that repo can ship different inits."
      ;;
  esac
  if [ -n "$pins_urunit" ] && [ "$mk_urunit" != "$pins_urunit" ]; then
    lag "agent.mk urunit is $mk_urunit, boot-assets/PINS is $pins_urunit"
  fi
fi

# ---- 4. urunit: PINS and urunc's own urunit.pin ----
#
# urunc writes urunit.conf, and the urunit it is tested with is the one its
# packaging/container-initrd/urunit.pin names at URUNC_REF. The initrd here has
# to carry that same urunit, or the guest reads a configuration from a urunc it
# was never built against. URUNIT_PIN overrides the source, as the others do.
URUNIT_PIN="${URUNIT_PIN:-https://raw.githubusercontent.com/$WANT_REPO_SLUG/$pins_ref/packaging/container-initrd/urunit.pin}"
urunc_pin="$(read_source "$URUNIT_PIN" | sed -n 's/^URUNIT_REF=\([0-9a-f]\{40\}\)$/\1/p' | head -1)"
if [ -z "$urunc_pin" ]; then
  bad "urunc $short has no urunit.pin naming a commit ($URUNIT_PIN)"
else
  note "urunc urunit.pin           $urunc_pin  (urunit, at urunc $short)"
  if [ -n "$pins_urunit" ] && [ "$urunc_pin" != "$pins_urunit" ]; then
    bad "urunc $short pins urunit $urunc_pin, boot-assets/PINS is $pins_urunit"
  fi
fi

if [ "$fail" != 0 ]; then
  echo "!! a guest-component pin has diverged." >&2
  echo "   urunc moves in both at once:" >&2
  echo "     boot-assets/PINS  URUNC_REF" >&2
  echo "     hull/internal/urunckeys/go.mod  replace => github.com/$WANT_REPO_SLUG <pseudo-version>" >&2
  echo "   urunit moves in all three at once:" >&2
  echo "     boot-assets/PINS  URUNIT_REF" >&2
  echo "     community-images/images/agent.mk  URUNIT_REF" >&2
  echo "     urunc packaging/container-initrd/urunit.pin, at URUNC_REF" >&2
  exit 1
fi

if [ "$lagged" != 0 ]; then
  echo ">> OK here: PINS and urunc $short agree on urunit $pins_urunit."
  echo "   hull or community-images has not followed these pins yet (~~ above). They"
  echo "   move once this is published; COHERENCE_STRICT=1 fails on it."
  exit 0
fi

echo ">> OK. both pin urunc at $pins_ref, and all three pin urunit at $pins_urunit"
