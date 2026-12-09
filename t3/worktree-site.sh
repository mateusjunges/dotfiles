#!/usr/bin/env bash
#
# Entry point for worktree sites: T3's setup script, the Claude hooks in
# claude/settings.json and the sweep all call this, and it runs the implementation
# for this machine's local PHP environment. Both take the same arguments; see them
# for what each one does.
#
#   macOS   worktree-site-herd.sh   Herd sites and Herd's MySQL
#   Linux   worktree-site-lerd.sh   lerd (https://lerd.sh) sites and lerd's MySQL

# Resolved through symlinks, since bin/worktree-site links here.
dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"

case "$(uname -s)" in
    Darwin) exec "$dir/worktree-site-herd.sh" "$@" ;;
    Linux)  exec "$dir/worktree-site-lerd.sh" "$@" ;;
    *)      echo "worktree-site: no implementation for $(uname -s)" >&2; exit 0 ;;
esac
