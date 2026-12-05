#!/usr/bin/env bash
# verify_salvium_sources.sh <monero_c dir> tree|patched|state   |   verify_salvium_sources.sh - inputs <commit>...
#   tree     a freshly prepared tree (Salvium v1.1.3c, monero_c's patches, wrapper and fix-av patches; the wallet
#            patches are not applied yet) is byte for byte the tested one, compared without its .git entries,
#            contrib/depends/sources and __pycache__ folders: file
#            contents, symbolic links (with their targets) and executable files are all part of the hash.  Only
#            meant for a tree that has not been built in yet
#   inputs   (no directory needed, give any word) hash of everything the preparation is built from: the commits given as
#            further arguments, all patch files, the expected-* files and the scripts that prepare, build and verify
#            (tools/dart/{env,salvium_env,util}.dart, bin/prepare_monero_c.dart, bin/build_libs.dart, this script);
#            prepare_monero_c.dart stores it in the stamp and prepares again when it differs
#   patched  after the wallet patches: the 10 files they change are the tested ones, and so is everything that goes
#            into the compiler: the tree ids printed by `state`, compared with expected-source-trees.txt
#   state    prints them
set -euo pipefail
unset CDPATH
[ $# -ge 2 ] || { echo "usage: $0 <monero_c dir> tree|patched|state | $0 - inputs <commit>..." >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"; exp="$here/../patches/salvium-1.1.3c"
if [ "$(uname)" = Darwin ]; then HASH=(shasum -a 256); else HASH=(sha256sum); fi
if [ "${2:-}" != inputs ]; then cd "$1"; fi
# What the compiler gets: for monero_c and for Salvium and each submodule inside it, the id of the tree that its
# commit plus its working directory make (tracked files, staged or not, and new files).  A temporary index is used,
# so that neither `git add`, `assume-unchanged` nor new files can hide a change.  The stamp and the marker file that
# the tools write are left out.  Nothing that git is told to ignore is left out silently: only the build folders
# below may exist as ignored files, anything else (a planted precompiled header, say) fails the check.  Git runs
# without user and system configuration, without line-ending conversion and without attribute files, and the check
# fails if a repository has info/attributes, an include of other configuration files or a filter set up, since a clean
# filter could show other content.  Attribute files that are tracked inside a repository (rapidjson's `* text=auto`)
# still apply: for those files, line endings are compared after git's normalization.  The ids are SHA-1 tree ids
# (git's collision-detecting SHA-1); only the `tree` mode below hashes file contents with SHA-256.
# Git variables of the caller (another repository, injected configuration) are dropped.
for v in $(env | sed -n 's/^\(GIT_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$v"; done
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1 HOME=/nonexistent XDG_CONFIG_HOME=/nonexistent
TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
# (command-line settings win over the repository's own: no hooks (the index is written below), no sparse checkout,
# whose skip-worktree entries would hide changed files, and no hidden mode or symlink changes)
GITOPTS="-c core.autocrlf=false -c core.attributesFile=/dev/null -c core.excludesFile=/dev/null -c core.safecrlf=false -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.sparseCheckout=false -c core.filemode=true -c core.symlinks=true"
g() { git $GITOPTS "$@"; }
sane_repo() { # <repo dir> [regex of the ignored paths that may exist]
  local d="$1" allowed="${2:-^$}" attr cfg bad
  attr="$(g -C "$d" rev-parse --git-path info/attributes)"; case "$attr" in /*) ;; *) attr="$d/$attr" ;; esac
  if [ -e "$attr" ]; then echo "$d: $attr exists" >&2; exit 1; fi
  cfg="$(g -C "$d" config --local --get-regexp '^(filter\.|include\.|includeif\.|extensions\.worktreeconfig|core\.(hookspath|fsmonitor|attributesfile|excludesfile))' || true)"
  if [ -n "$cfg" ]; then echo "$d: unexpected git configuration: $cfg" >&2; exit 1; fi
  bad="$(g -C "$d" ls-files -o -i --exclude-standard --directory | { grep -Ev "$allowed" || true; })"
  if [ -n "$bad" ]; then echo "$d: ignored files that the build would use: $bad" >&2; exit 1; fi
}
tree_of() { # <repo dir> [pathspec to leave out]
  local idx="$TMPD/index"; rm -f "$idx"
  GIT_INDEX_FILE="$idx" g -C "$1" read-tree HEAD || exit 1
  GIT_INDEX_FILE="$idx" g -C "$1" add -A -- . ':!.salvium-prepared' ':!.patch-applied' ${2:+":!$2"} || exit 1
  GIT_INDEX_FILE="$idx" g -C "$1" write-tree || exit 1
  rm -f "$idx"
}
state() {
  sane_repo . '^(contrib/depends/(built|sources|work|[a-z0-9_.]+-[a-z0-9_.-]+)|release|salvium_libwallet2_api_c/build)/$'
  sane_repo salvium
  # (the id is assigned first: a failing tree_of inside echo "$(...)" would leave an empty id and exit status 0)
  local t
  t="$(tree_of . salvium)" || exit 1; echo "tree . $t"
  t="$(tree_of salvium)" || exit 1; echo "tree salvium $t"
  g -C salvium submodule foreach --quiet --recursive 'echo "$displaypath"' | while IFS= read -r sub; do
    sane_repo "salvium/$sub"
    t="$(tree_of "salvium/$sub")" || exit 1; echo "tree salvium/$sub $t"
  done
}
case "$2" in
  state) state ;;
  tree)
    list="$TMPD/list"
    skip=(-not -name .git -not -path '*/.git/*' -not -path './contrib/depends/sources/*' -not -path '*/__pycache__/*')
    {
      find . -type f "${skip[@]}" -print0 | LC_ALL=C sort -z | xargs -0 "${HASH[@]}"
      find . -type l "${skip[@]}" -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do printf 'link %s -> %s\n' "$l" "$(readlink "$l")"; done
      find . -type f -perm -u+x "${skip[@]}" -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' x; do printf 'exec %s\n' "$x"; done
    } > "$list"
    got="$("${HASH[@]}" < "$list" | cut -d' ' -f1)"
    echo "prepared tree: $(wc -l < "$list" | tr -d ' ') entries, $got"
    if [ "$got" != "$(cat "$exp/expected-prepared-tree.sha256")" ]; then
      out="${TREE_LIST_OUT:-$(mktemp "${TMPDIR:-/tmp}/salvium-prepared-tree.XXXXXX")}"; cp "$list" "$out"
      echo "the prepared tree is not the expected one (list kept in $out)" >&2
      exit 1
    fi
    ;;
  patched)
    n="$(grep -c . "$exp/expected-patched-files.sha256")"
    [ "$n" = 10 ] || { echo "expected-patched-files.sha256 lists $n files, not 10" >&2; exit 1; }
    "${HASH[@]}" --strict -c "$exp/expected-patched-files.sha256"
    if [ -n "$(find . \( -name '*.rej' -o -name '*.orig' \) -not -path './contrib/depends/*' -not -path '*/build/*' -print -quit)" ]; then
      echo "leftover .rej or .orig files: a patch did not apply cleanly" >&2; exit 1
    fi
    got="$(state)"
    if ! diff <(printf '%s\n' "$got") "$exp/expected-source-trees.txt"; then
      echo "the sources are not the prepared ones (diff above: < is this tree). Delete build/monero_c and run again." >&2; exit 1
    fi
    echo "Salvium sources verified: the 10 patched files and the source trees match" ;;
  inputs)
    shift 2
    {
      printf 'commit %s\n' ${@+"$@"}
      cd "$here/.."
      "${HASH[@]}" tools/verify_salvium_sources.sh tools/dart/env.dart tools/dart/salvium_env.dart tools/dart/util.dart tools/dart/bin/prepare_monero_c.dart tools/dart/bin/build_libs.dart
      find patches \( -type f -o -type l \) \( -name '*.patch' -o -name 'expected-*' \) -not -name '.*' -print0 | LC_ALL=C sort -z | xargs -0 "${HASH[@]}"
    } | "${HASH[@]}" | cut -d' ' -f1 ;;
  *) echo "usage: $0 <monero_c dir> tree|patched|state | $0 - inputs <commit>..." >&2; exit 2 ;;
esac
