# shellcheck shell=bash
# Shared helpers for sync-from-upstream.sh and sync-to-upstream.sh.
# This file is sourced, do not run it directly.

ORIGIN="${ORIGIN:-origin}"
UPSTREAM="${UPSTREAM:-upstream}"
BRANCH="${BRANCH:-main}"
UPSTREAM_URL="git@github.com:imp1sh/ansible_managemynetwork.git"

DRY_RUN=false
ASSUME_YES=false

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -n|--dry-run) DRY_RUN=true ;;
      -y|--yes) ASSUME_YES=true ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "Unknown argument: $1" ;;
    esac
    shift
  done
}

confirm() {
  local answer=""
  if "$ASSUME_YES"; then
    return 0
  fi
  read -r -p "$1 [y/N] " answer || true
  case "$answer" in
    y|Y|yes|j|J|ja) return 0 ;;
    *) return 1 ;;
  esac
}

# Remotes are local git configuration, so a fresh clone has no upstream yet.
fetch_remotes() {
  git remote get-url "$ORIGIN" >/dev/null 2>&1 ||
    die "Remote '$ORIGIN' does not exist."
  git remote get-url "$UPSTREAM" >/dev/null 2>&1 ||
    die "Remote '$UPSTREAM' does not exist. Add it with: git remote add $UPSTREAM $UPSTREAM_URL"

  info "Fetching $ORIGIN and $UPSTREAM"
  git fetch --quiet "$ORIGIN"
  git fetch --quiet "$UPSTREAM"

  local remote
  for remote in "$ORIGIN" "$UPSTREAM"; do
    git rev-parse --verify --quiet "refs/remotes/$remote/$BRANCH" >/dev/null ||
      die "Branch '$BRANCH' does not exist on '$remote'."
  done
}

# is_contained A B: true if B already contains every commit of A
is_contained() { git merge-base --is-ancestor "$1" "$2"; }

# list_commits A B: show the commits of B that A does not have
list_commits() { git --no-pager log --oneline --no-decorate "$1..$2"; }
