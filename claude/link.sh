#!/usr/bin/env bash
#
# Link the Claude Code configuration from these dotfiles into ~/.claude and register
# worktree sites with T3. Shared by claude/install.sh and script/agents; works on
# macOS and Linux.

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

# Worktree sites: T3 provisions each new worktree through its setup script,
# registered below as a default for every project, and a scheduled sweep reaps
# them for every T3 agent runtime. The hooks in settings.json call the script by
# its dotfiles path. t3/worktree-site.sh picks the Herd or lerd implementation.
python3 - "$HOME/.t3/userdata/settings.json" <<'PY'
import json, os, sys
path = sys.argv[1]
settings = json.load(open(path)) if os.path.exists(path) else {}
scripts = [s for s in settings.get("defaultProjectScripts", []) if s.get("id") != "setup-worktree"]
scripts.append({
    "id": "setup-worktree",
    "name": "Setup worktree",
    "command": '"$HOME/.dotfiles/t3/worktree-site.sh" --setup',
    "icon": "configure",
    "runOnWorktreeCreate": True,
    "async": True,
})
settings["defaultProjectScripts"] = scripts
os.makedirs(os.path.dirname(path), exist_ok=True)
tmp = path + ".tmp"
json.dump(settings, open(tmp, "w"), indent=2)
os.replace(tmp, path)
PY
"$DOTFILES_DIR/t3/sweeper.sh"
ln -sf "$DOTFILES_DIR/t3/worktree-site.sh" "$DOTFILES_DIR/bin/worktree-site"
