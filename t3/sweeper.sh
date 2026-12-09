#!/usr/bin/env bash
#
# Schedule `worktree-site.sh --sweep-all` every minute: a launchd agent on macOS,
# a systemd user timer on Linux. T3 has no hook for a worktree going away and only
# Claude reads the Claude hooks, so the sweep is what reaps worktrees for every agent.

set -e

T3_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$(uname -s)" in
    Darwin)
        mkdir -p ~/Library/LaunchAgents
        ln -sf "$T3_DIR/dev.junges.worktree-sites.plist" ~/Library/LaunchAgents/dev.junges.worktree-sites.plist
        launchctl bootout "gui/$(id -u)/dev.junges.worktree-sites" 2>/dev/null || true
        launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/dev.junges.worktree-sites.plist 2>/dev/null || true
        ;;
    Linux)
        mkdir -p ~/.config/systemd/user
        ln -sf "$T3_DIR/worktree-sites.service" ~/.config/systemd/user/worktree-sites.service
        ln -sf "$T3_DIR/worktree-sites.timer" ~/.config/systemd/user/worktree-sites.timer
        systemctl --user daemon-reload
        systemctl --user enable --now worktree-sites.timer >/dev/null 2>&1 || true
        ;;
esac
