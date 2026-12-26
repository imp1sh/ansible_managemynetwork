#!/usr/bin/env bash
# Merge changes from upstream (GitHub) and publish them to origin (git.lpv4.net).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/sync-common.sh
. "$SCRIPT_DIR/sync-common.sh"

usage() {
  cat <<EOF
Usage: ${0##*/} [-n|--dry-run] [-y|--yes] [-h|--help]

Merges $UPSTREAM/$BRANCH into the local $BRANCH, then pushes $BRANCH to $ORIGIN.
Use it after merging a pull request on GitHub.

  -n, --dry-run  fetch and show what would happen, change nothing else
  -y, --yes      push without asking
  -h, --help     show this help

Never rebases and never force-pushes.
Override the names with the variables ORIGIN, UPSTREAM and BRANCH.
EOF
}

# Everything runs inside main(), because the merge may update this very file.
main() {
  parse_args "$@"
  cd "$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)"

  local origin_ref="refs/remotes/$ORIGIN/$BRANCH"
  local upstream_ref="refs/remotes/$UPSTREAM/$BRANCH"

  if git rev-parse --verify --quiet MERGE_HEAD >/dev/null; then
    die "A merge is in progress. Finish it with 'git commit' or cancel it with 'git merge --abort'."
  fi
  [ "$(git symbolic-ref --quiet --short HEAD || true)" = "$BRANCH" ] ||
    die "Please switch to '$BRANCH' first: git switch $BRANCH"
  if ! "$DRY_RUN" && [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    die "You have uncommitted changes. Commit or stash them first."
  fi

  fetch_remotes

  # Catch up with origin first
  if ! is_contained "$origin_ref" HEAD; then
    is_contained HEAD "$origin_ref" ||
      die "Local $BRANCH and $ORIGIN/$BRANCH have diverged. Reconcile them first."
    info "New commits on $ORIGIN/$BRANCH:"
    list_commits HEAD "$origin_ref"
    "$DRY_RUN" || git merge --quiet --ff-only "$origin_ref"
  fi

  # Bring in upstream
  if is_contained "$upstream_ref" HEAD || is_contained "$upstream_ref" "$origin_ref"; then
    info "Nothing new on $UPSTREAM/$BRANCH."
  else
    info "New commits on $UPSTREAM/$BRANCH:"
    git --no-pager log --oneline --no-decorate "$upstream_ref" --not HEAD "$origin_ref"
    if ! "$DRY_RUN"; then
      git merge --ff --no-edit "$upstream_ref" ||
        die "The merge did not complete. Resolve the conflicts, run 'git add' and 'git commit', then run this script again. To cancel: git merge --abort"
    fi
  fi

  if "$DRY_RUN"; then
    if ! is_contained HEAD "$origin_ref"; then
      info "Local commits that would be pushed to $ORIGIN as well:"
      list_commits "$origin_ref" HEAD
    fi
    info "Dry run, nothing was merged or pushed."
    return 0
  fi

  # Publish to origin
  if is_contained HEAD "$origin_ref"; then
    info "$ORIGIN/$BRANCH is up to date."
    return 0
  fi
  info "Commits to push to $ORIGIN/$BRANCH:"
  list_commits "$origin_ref" HEAD
  if confirm "Push to $ORIGIN?"; then
    git push "$ORIGIN" "HEAD:refs/heads/$BRANCH"
    info "Done."
  else
    info "Not pushed. Push later with: git push $ORIGIN $BRANCH"
  fi
}

main "$@"
exit
