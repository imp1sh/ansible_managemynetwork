#!/usr/bin/env bash
# Publish what is on origin (git.lpv4.net) to upstream (GitHub).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/sync-common.sh
. "$SCRIPT_DIR/sync-common.sh"

usage() {
  cat <<EOF
Usage: ${0##*/} [-n|--dry-run] [-y|--yes] [-h|--help]

Pushes $ORIGIN/$BRANCH to $UPSTREAM/$BRANCH, together with the v* tags of that
branch that $UPSTREAM does not have yet. Only publishes what is already on
$ORIGIN, your local branch and working tree are not touched.

  -n, --dry-run  fetch and show what would be pushed, push nothing
  -y, --yes      push without asking
  -h, --help     show this help

Never force-pushes. If $UPSTREAM has commits that $ORIGIN lacks, run
sync-from-upstream.sh first.
Override the names with the variables ORIGIN, UPSTREAM and BRANCH.
EOF
}

# remote_tags REMOTE: sorted names of the v* tags on a remote
remote_tags() {
  local refs
  refs="$(git ls-remote --refs --tags "$1" 'refs/tags/v*')" ||
    die "Could not read the tags of '$1'."
  printf '%s\n' "$refs" | sed -n 's|^.*refs/tags/||p' | LC_ALL=C sort
}

main() {
  parse_args "$@"
  cd "$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)"

  local origin_ref="refs/remotes/$ORIGIN/$BRANCH"
  local upstream_ref="refs/remotes/$UPSTREAM/$BRANCH"
  local origin_tags upstream_tags branch_tags new_tags tag
  local refspecs=()

  fetch_remotes

  if ! is_contained "$upstream_ref" "$origin_ref"; then
    info "Commits on $UPSTREAM/$BRANCH that $ORIGIN/$BRANCH does not have:"
    list_commits "$origin_ref" "$upstream_ref"
    die "Run scripts/sync-from-upstream.sh first."
  fi

  if git rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null &&
    ! is_contained "refs/heads/$BRANCH" "$origin_ref"; then
    warn "Local $BRANCH has commits that are not on $ORIGIN yet. They will not be published:"
    list_commits "$origin_ref" "refs/heads/$BRANCH" >&2
  fi

  if ! is_contained "$origin_ref" "$upstream_ref"; then
    info "Commits to push to $UPSTREAM/$BRANCH:"
    list_commits "$upstream_ref" "$origin_ref"
    refspecs+=("$origin_ref:refs/heads/$BRANCH")
  fi

  # Tags on origin, missing on upstream, and part of the branch
  origin_tags="$(remote_tags "$ORIGIN")"
  upstream_tags="$(remote_tags "$UPSTREAM")"
  branch_tags="$(git tag --list 'v*' --merged "$origin_ref" | LC_ALL=C sort)"
  new_tags="$(LC_ALL=C comm -23 <(printf '%s\n' "$origin_tags") <(printf '%s\n' "$upstream_tags") |
    LC_ALL=C comm -12 - <(printf '%s\n' "$branch_tags"))"
  for tag in $new_tags; do
    info "Tag to push to $UPSTREAM: $tag"
    refspecs+=("refs/tags/$tag:refs/tags/$tag")
  done

  if [ "${#refspecs[@]}" -eq 0 ]; then
    info "$UPSTREAM/$BRANCH is up to date."
    return 0
  fi
  if "$DRY_RUN"; then
    info "Dry run, nothing was pushed."
    return 0
  fi
  if confirm "Push to $UPSTREAM?"; then
    git push --atomic "$UPSTREAM" "${refspecs[@]}"
    info "Done."
  else
    info "Not pushed."
  fi
}

main "$@"
exit
