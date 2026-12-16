#!/bin/bash
# Print muesli's build number (CFBundleVersion, and sparkle:version in the update feed).
#
#   build number = BASE + the number of commits reachable from HEAD
#
# Sparkle decides "newer" by the build number alone, so it must grow with every release.
# The commit count does that on main. BASE is there because this repository began again as a
# single commit at 1.0.2, while copies released before that carry build numbers up to FLOOR
# (1.0.1 is build 174): without it the count would have restarted at 1 and those copies would
# never be offered an update. Never lower BASE, and do not rewrite main's history.
#
# Refuses (exit 1) a number that is not above FLOOR. Outside a git checkout the count is 0.
#
#   scripts/build-number.sh [<repository folder>]     default: the folder above this script
set -euo pipefail

BASE=1000    # the first public commit is build 1001
FLOOR=174    # the highest build number released before BASE existed

REPO=${1:-$(dirname "$0")/..}
COUNT=$(git -C "$REPO" rev-list --count HEAD 2>/dev/null || echo 0)
[[ $COUNT =~ ^[0-9]+$ ]] || COUNT=0
BUILD=$((BASE + COUNT))
if (( BUILD <= FLOOR )); then
  echo "!! build number $BUILD is not above $FLOOR, the highest one already released" >&2
  exit 1
fi
echo "$BUILD"
