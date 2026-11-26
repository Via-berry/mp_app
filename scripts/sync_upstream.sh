#!/usr/bin/env bash
set -euo pipefail

REMOTE="${1:-upstream}"
BRANCH="${2:-v2}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Error: $REPO_ROOT is not a Git repository." >&2
  exit 1
fi

CURRENT_BRANCH="$(git symbolic-ref --quiet --short HEAD || true)"
if [[ -z "$CURRENT_BRANCH" ]]; then
  echo "Error: HEAD is detached. Checkout a local branch before syncing $REMOTE/$BRANCH." >&2
  exit 1
fi

if ! git remote get-url "$REMOTE" >/dev/null 2>&1; then
  echo "Error: Git remote '$REMOTE' is not configured." >&2
  exit 1
fi

if [[ -n "$(git status --porcelain)" ]]; then
  echo "Error: Working tree is not clean (uncommitted or untracked changes detected)." >&2
  echo "Please commit, stash, or clean your local changes before syncing $REMOTE/$BRANCH." >&2
  git status --short >&2
  exit 1
fi

for git_state_ref in MERGE_HEAD REBASE_HEAD CHERRY_PICK_HEAD; do
  if git rev-parse -q --verify "$git_state_ref" >/dev/null 2>&1; then
    echo "Error: A Git operation ($git_state_ref) is already in progress. Resolve or abort it before running this script." >&2
    exit 1
  fi
done

echo "Fetching $REMOTE/$BRANCH..."
git fetch "$REMOTE" "$BRANCH"

REMOTE_REF="refs/remotes/$REMOTE/$BRANCH"
if ! git show-ref --verify --quiet "$REMOTE_REF"; then
  echo "Error: Remote ref '$REMOTE_REF' was not found after fetch." >&2
  exit 1
fi

if git show-ref --verify --quiet "refs/heads/$REMOTE/$BRANCH"; then
  echo "Error: Local branch 'refs/heads/$REMOTE/$BRANCH' shadows '$REMOTE_REF'. Rename or delete it before merging." >&2
  exit 1
fi

echo "Merging $REMOTE/$BRANCH into $CURRENT_BRANCH..."
if ! git merge --no-edit "$REMOTE/$BRANCH"; then
  echo "Merge stopped due to conflicts or merge error. Resolve conflicts manually and run 'git commit'." >&2
  exit 1
fi

echo "Sync complete: $CURRENT_BRANCH is now at $(git rev-parse --short HEAD)."
