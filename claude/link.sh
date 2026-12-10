#!/usr/bin/env bash
#
# Link the Claude Code configuration from these dotfiles into ~/.claude. Shared by
# claude/install.sh and script/agents; works on macOS and Linux.

set -e

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

mkdir -p ~/.claude
ln -sf "$DOTFILES_DIR/claude/CLAUDE.md" ~/.claude/CLAUDE.md
ln -sf "$DOTFILES_DIR/claude/laravel-php-guidelines.md" ~/.claude/laravel-php-guidelines.md
ln -sf "$DOTFILES_DIR/claude/settings.json" ~/.claude/settings.json
ln -sf "$DOTFILES_DIR/claude/statusline.sh" ~/.claude/statusline.sh

# The whole agents directory is a link into the repo.
rm -rf ~/.claude/agents
ln -sf "$DOTFILES_DIR/claude/agents" ~/.claude/agents
