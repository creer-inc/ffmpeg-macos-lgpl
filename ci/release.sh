#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
#
# Release helpers shared by the workflows. Needs gh with GH_TOKEN, and GITHUB_REPOSITORY.
#
#   ci/release.sh absent <tag>
#       Fail unless neither a release (drafts included, when the token can see them) nor a
#       git tag named <tag> exists. Any error other than "not found" fails too: an API error
#       must not read as "absent".
#
#   ci/release.sh publish <tag> <commit> <notes-file> <dir>
#       Create the tag <tag> at <commit> (refused by GitHub if it already exists), create a
#       draft release on that tag with every file in <dir>, then publish it. If anything fails
#       before the release is published, the draft and the tag this run created are deleted,
#       so the same tag can be tried again.
set -euo pipefail

die() {
  echo "release.sh: $*" >&2
  exit 1
}

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
: "${GH_TOKEN:?GH_TOKEN is not set}"
repo="$GITHUB_REPOSITORY"

# Prints "yes" or "no" for whether GET <path> exists; fails on any other error.
exists() {
  local err
  err="$(mktemp)"
  if gh api "$1" --silent 2>"$err"; then
    rm -f "$err"
    echo yes
  elif grep -q 'HTTP 404' "$err"; then
    rm -f "$err"
    echo no
  else
    cat "$err" >&2
    rm -f "$err"
    die "GET $1 failed"
  fi
}

absent() {
  local tag="$1" found listed
  # A wrong repository name or an unauthorised token would otherwise read as "absent".
  gh api "repos/$repo" --silent || die "cannot read repository $repo"
  # Assigned separately so that a failing lookup stops the script under set -e.
  found="$(exists "repos/$repo/git/ref/tags/$tag")"
  [[ "$found" == no ]] || die "tag $tag already exists"
  found="$(exists "repos/$repo/releases/tags/$tag")"
  [[ "$found" == no ]] || die "release $tag already exists"
  # A draft release may have no git tag yet, and releases/tags/<tag> does not return drafts;
  # drafts are listed only to tokens that can write.
  listed="$(gh api --paginate "repos/$repo/releases?per_page=100" --jq '.[].tag_name')"
  if grep -qxF -- "$tag" <<<"$listed"; then
    die "a release (possibly a draft) named $tag already exists"
  fi
  echo "release.sh: $tag is free"
}

draft_id() {
  gh api --paginate "repos/$repo/releases?per_page=100" \
    --jq ".[] | select(.tag_name == \"$1\" and .draft) | .id"
}

# Undo a publish that stopped before the release went public. Only called after this run
# created the tag, so it never removes something another run made.
undo_publish() {
  local tag="$1" id ids
  echo "release.sh: publishing $tag failed; removing its draft and tag" >&2
  ids="$(draft_id "$tag" || true)"
  [[ -n "$ids" ]] ||
    echo "release.sh: found no draft of $tag; if one was created, delete it by hand" >&2
  for id in $ids; do
    gh api -X DELETE "repos/$repo/releases/$id" --silent || echo "release.sh: could not delete draft $id" >&2
  done
  gh api -X DELETE "repos/$repo/git/refs/tags/$tag" --silent ||
    echo "release.sh: could not delete tag $tag; delete it by hand before retrying" >&2
}

publish() {
  local tag="$1" commit="$2" notes="$3" dir="$4" id
  [[ -f "$notes" ]] || die "notes file not found: $notes"
  [[ -d "$dir" ]] || die "asset folder not found: $dir"
  absent "$tag"
  gh api -X POST "repos/$repo/git/refs" -f "ref=refs/tags/$tag" -f "sha=$commit" --silent ||
    die "could not create tag $tag at $commit"
  trap 'undo_publish "$tag"' EXIT
  gh release create "$tag" --repo "$repo" --verify-tag --draft --title "$tag" \
    --notes-file "$notes" "$dir"/*
  id="$(draft_id "$tag")"
  [[ "$id" =~ ^[0-9]+$ ]] || die "could not find the one draft release of $tag"
  gh api -X PATCH "repos/$repo/releases/$id" -F draft=false --silent
  trap - EXIT
  echo "release.sh: published $tag"
}

case "${1:-}" in
absent)
  [[ $# -eq 2 ]] || die "usage: release.sh absent <tag>"
  absent "$2"
  ;;
publish)
  [[ $# -eq 5 ]] || die "usage: release.sh publish <tag> <commit> <notes-file> <dir>"
  publish "$2" "$3" "$4" "$5"
  ;;
*)
  die "usage: release.sh absent <tag> | publish <tag> <commit> <notes-file> <dir>"
  ;;
esac
