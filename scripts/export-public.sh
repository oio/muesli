#!/bin/bash
# Make a fresh single-commit repository from the tree of HEAD, for publishing. Nothing is pushed.
#
#   MUESLI_LEAK_PATTERNS=<file> scripts/export-public.sh <version>      e.g. 1.0.2
#
# It writes <temp folder>/muesli: the files of HEAD (git archive, so only what is committed) as one
# commit "muesli <version> (initial public release)" on main, and prints that path as the last
# line on stdout. Everything else goes to stderr.
#
# It refuses when:
#   - the working tree has uncommitted or untracked files (the export would not be what you see);
#   - the leak check finds anything in the exported tree: file names and contents are searched
#     for the patterns below and for those in the file MUESLI_LEAK_PATTERNS (one Perl regular
#     expression per line, case is ignored, lines starting with # are comments), and gitleaks
#     looks for secrets;
#   - the commit does not hold exactly the tree of HEAD.
#
# The pattern file is required and is not in this repository: it lists what must not be
# published (names of machines and people, internal addresses), which is itself not for
# publishing. The built-in patterns are the generic ones.
#
#   MUESLI_GITLEAKS   the gitleaks command (default: nix run nixpkgs#gitleaks --)
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "!! $*" >&2; exit 1; }
say() { echo "$*" >&2; }

AUTHOR_NAME="muesli"
AUTHOR_EMAIL="261743618+clawdia67@users.noreply.github.com"

# Generic patterns. Each is written so that it does not match its own text in this file.
BUILTIN=(
  '(?-i)/Users/[a-z0-9_]'                                              # a home folder path
  '\b100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}\b'   # CGNAT / tailnet address
  '\b192\.168\.[0-9]{1,3}\.[0-9]{1,3}\b'                                 # private addresses
  '\b10\.(?!0\.0\.1\b)[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\b'           # (10.0.0.1 is a test value)
  '\.ts\.n[e]t\b'
  't[a]ilscale'
  'n[i]xos'
  'BEGIN [A-Z ]*PRIV[A]TE KEY'
)

VERSION=${1:-}
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "usage: MUESLI_LEAK_PATTERNS=<file> scripts/export-public.sh <version>   (x.y.z)"
PATTERNS=${MUESLI_LEAK_PATTERNS:-}
[[ -n $PATTERNS && -r $PATTERNS ]] || die "set MUESLI_LEAK_PATTERNS to the pattern file (see the comment at the top of this script)"
read -r -a GITLEAKS <<< "${MUESLI_GITLEAKS:-nix run nixpkgs#gitleaks --}"

[[ $(git rev-parse --is-inside-work-tree 2>/dev/null) == true ]] || die "not a git checkout"
DIRTY=$(git status --porcelain)
[[ -z $DIRTY ]] || { say "$DIRTY"; die "the working tree has uncommitted or untracked files; commit or remove them first"; }

GREP=(-i -P)
COUNT=0
for pattern in "${BUILTIN[@]}"; do GREP+=(-e "$pattern"); done
while IFS= read -r line || [[ -n $line ]]; do
  [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
  GREP+=(-e "$line"); COUNT=$((COUNT + 1))
done < "$PATTERNS"
[[ $COUNT -gt 0 ]] || die "$PATTERNS holds no patterns"

TMP=${TMPDIR:-/tmp}
OUT=$(mktemp -d "${TMP%/}/muesli-public.XXXXXX")
TREE="$OUT/muesli"
mkdir "$TREE"
git archive --format=tar HEAD | tar -x -C "$TREE"
say "== exported $(git rev-parse --short HEAD) to $TREE ($(find "$TREE" -type f | wc -l | tr -d ' ') files)"

# 1. The patterns, over file names, text files, and then binary files. git grep is used for its
#    Perl expressions (macOS grep has none); exit status 1 is "nothing found".
search() {  # search <folder> <git grep arguments…>: status 0 when something was found
  local folder=$1 status=0; shift
  (cd "$folder" && GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git grep --no-index "$@") >&2 || status=$?
  [[ $status -le 1 ]] || die "the leak check could not run (git grep exit $status)"
  return $status
}
say "== leak check: ${#BUILTIN[@]} built-in patterns, $COUNT from the pattern file"
(cd "$TREE" && find . -mindepth 1 | sort) > "$OUT/names.txt"
FOUND=0
if search "$OUT" -n "${GREP[@]}" -- names.txt; then say "!! a file name matches"; FOUND=1; fi
if search "$TREE" -I -n "${GREP[@]}" -- .; then say "!! a file's text matches"; FOUND=1; fi
if [[ $FOUND == 0 ]] && search "$TREE" -a -l "${GREP[@]}" -- .; then say "!! a binary file matches"; FOUND=1; fi
rm -f "$OUT/names.txt"
[[ $FOUND == 0 ]] || die "leak check failed; nothing was committed ($TREE is left for a look)"
say "   patterns: no match"

# 2. Secrets.
say "== ${GITLEAKS[*]} dir $TREE --no-banner --redact"
"${GITLEAKS[@]}" dir "$TREE" --no-banner --redact >&2 \
  || die "gitleaks found something or could not run; nothing was committed ($TREE is left for a look)"

# 3. One commit, made without the user's git configuration (no hooks, no signing, no excludes).
new() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C "$TREE" "$@"; }
new init -q -b main
new add -A -f
GIT_AUTHOR_NAME=$AUTHOR_NAME GIT_AUTHOR_EMAIL=$AUTHOR_EMAIL \
GIT_COMMITTER_NAME=$AUTHOR_NAME GIT_COMMITTER_EMAIL=$AUTHOR_EMAIL \
  new commit -q -m "muesli $VERSION (initial public release)"
[[ $(new rev-parse 'HEAD^{tree}') == $(git rev-parse 'HEAD^{tree}') ]] \
  || die "the commit in $TREE does not hold the tree of HEAD"
[[ $(new rev-list --count HEAD) == 1 && -z $(new status --porcelain) ]] || die "$TREE is not one clean commit"

say "== $(new log -1 --format='%h %an <%ae> %s')"
say "   tree $(new rev-parse 'HEAD^{tree}') (the tree of HEAD here), build number $("$TREE/scripts/build-number.sh" "$TREE")"
say "   not pushed"
echo "$TREE"
