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

if git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
  echo "Error: A Git merge is already in progress. Resolve or abort it before running this script." >&2
  exit 1
fi

echo "Fetching $REMOTE/$BRANCH..."
git fetch "$REMOTE" "$BRANCH"

echo "Merging $REMOTE/$BRANCH into $(git branch --show-current)..."
if ! git merge --no-edit "$REMOTE/$BRANCH"; then
  echo "Merge stopped due to conflicts or merge error. Resolve conflicts manually and run 'git commit'." >&2
  exit 1
fi

echo "Sync complete: $(git branch --show-current) is now at $(git rev-parse --short HEAD)."
