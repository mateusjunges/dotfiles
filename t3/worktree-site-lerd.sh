#!/usr/bin/env bash
#
# Give every T3 worktree its own site and database on a Linux machine running lerd
# (https://lerd.sh), so a branch can be opened in a browser and migrated without
# touching the main clone. This is the Linux implementation; worktree-site.sh picks
# it (or the Herd one on macOS). The commands are the same as the Herd version's:
#
#   worktree-site --setup        provision the worktree T3 just created (the T3 setup
#                                script, registered as a default project script)
#   worktree-site                provision $PWD (idempotent)
#   worktree-site --context      one line about $PWD's site, for an agent hook to inject
#   worktree-site --status       print the state recorded for $PWD
#   worktree-site --sweep-all    reap settled worktrees, drop databases of removed ones,
#                                keep redirect URLs on the current host (systemd timer)
#   worktree-site --reap [-n]    tear down worktrees whose T3 thread is settled
#   worktree-site --prune        forget worktrees that are gone, dropping their databases
#   worktree-site --hook-remove  tear down the worktree named on stdin (agent hook)
#   worktree-site --hook-end     sweep after an agent session ends (agent hook)
#
# The site itself is lerd's: once the main clone is linked, lerd serves each of its
# git worktrees at https://<branch>.<site>.test, writes the worktree's .env, follows
# branch renames and drops the site when the worktree goes. What this script adds:
#
#   - a database per worktree, <main database>_<branch>, filled from
#     storage/database/copy.dump when the project keeps one (then migrated), or by
#     migrate:fresh --seed when it does not. sqlite projects get a file in the worktree.
#   - Composer and npm dependencies, Wayfinder types and a production asset build.
#   - teardown of settled worktrees (only when nothing in them is unpushed) and of the
#     databases of worktrees that are gone.
#
# The database is named after the branch at provisioning time and keeps that name
# when the branch is renamed later; the site follows the rename (lerd does that).
#
set -uo pipefail

WORKTREE_ROOT="$HOME/.t3/worktrees"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/worktree-sites"
LOG="$STATE_DIR/provision.log"
LERD_SITES="$HOME/.local/share/lerd/sites.yaml"
DUMP_RELATIVE="storage/database/copy.dump"
BRANCH_WAIT=60    # seconds to wait for T3 to name the branch

# lerd's shims (php, composer, node, npm) first: php runs in lerd's PHP container.
export PATH="$HOME/.local/share/lerd/bin:$HOME/.local/bin:$PATH"
# lerd's MySQL, published on the host's loopback.
MYSQL_HOST=127.0.0.1
MYSQL_PORT=3306
export MYSQL_PWD=lerd

mkdir -p "$STATE_DIR"

log() {
    [[ -f "$LOG" && "$(wc -c <"$LOG")" -gt 1048576 ]] && { tail -n 500 "$LOG" >"$LOG.trim" && mv "$LOG.trim" "$LOG"; }
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"
    [[ -z "${ECHO_LOG:-}" ]] || printf '%s\n' "$*"
}
slug() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]\{1,\}/-/g; s/^-//; s/-$//'; }
digest() { printf '%s' "$1" | sha1sum | cut -c1-12; }
state_file() { printf '%s/%s.env' "$STATE_DIR" "$(digest "$1")"; }
env_value() { grep -E "^$2=" "$1" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"'\'' '; }

set_env_value() {
    local file="$1" key="$2" value="$3"
    if grep -qE "^$key=" "$file"; then
        sed -i -E "s|^$key=.*|$key=$value|" "$file"
    else
        printf '%s=%s\n' "$key" "$value" >>"$file"
    fi
}

mysql_run() { mysql -h "$MYSQL_HOST" -P "$MYSQL_PORT" -u root "$@"; }

main_clone() {
    local common
    common="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
    dirname "$common"
}

lerd_linked() { grep -qE "^\s+path: $1\$" "$LERD_SITES" 2>/dev/null; }

# A Laravel app under the T3 worktree root whose main clone lerd serves. Anything
# else is skipped silently, so other repositories cost nothing.
qualifies() {
    local dir="$1" main
    [[ "$dir" == "$WORKTREE_ROOT"/* ]] || return 1
    [[ -f "$dir/artisan" && -f "$dir/composer.json" ]] || return 1
    command -v lerd >/dev/null || return 1
    main="$(main_clone "$dir")" || return 1
    lerd_linked "$main"
}

current_branch() {
    local branch
    branch="$(git -C "$1" rev-parse --abbrev-ref HEAD 2>/dev/null)"
    printf '%s' "${branch##*/}"
}

# T3 creates the worktree on a placeholder branch and names it from the thread's
# first message, right after it starts this script.
placeholder_branch() { [[ "$1" =~ ^[0-9a-f]{6,}$ ]]; }

wait_for_branch() {
    local dir="$1" waited=0
    placeholder_branch "$(current_branch "$dir")" || return 0
    log "waiting for T3 to name the branch"
    while placeholder_branch "$(current_branch "$dir")" && (( waited < BRANCH_WAIT )); do
        sleep 2; waited=$((waited + 2))
    done
    placeholder_branch "$(current_branch "$dir")" && log "branch still unnamed after ${BRANCH_WAIT}s: using the placeholder"
    return 0
}

# lerd's watcher sets a new worktree up on its own: .env, composer install and npm
# install. Installing alongside it corrupts node_modules, so wait until it is done.
lerd_wait() { ( cd / && lerd worktree wait "$1" --timeout 5m ) >>"$LOG" 2>&1; }

# lerd's own `npm install` rewrites package-lock.json, which would put an unrelated
# diff on every branch. Lock files are put back as committed; the installs below
# then follow them.
restore_lockfiles() {
    local dir="$1" f
    for f in package-lock.json composer.lock pnpm-lock.yaml yarn.lock bun.lock; do
        git -C "$dir" ls-files --error-unmatch "$f" >/dev/null 2>&1 || continue
        git -C "$dir" diff --quiet -- "$f" && continue
        git -C "$dir" checkout -- "$f" && log "restored $f (rewritten by lerd's install)"
    done
}

# The host lerd serves the worktree on, from its nginx config. lerd keeps (and even
# rewrites) the config of an earlier branch name after a rename, so the one named after
# the current branch (lerd's label is the full branch name with / as -) wins, and the
# newest one only when none is.
lerd_url() {
    local dir="$1" confs conf label name
    confs="$(grep -lF "root \"$dir/public\";" "$HOME"/.local/share/lerd/nginx/conf.d/*.conf 2>/dev/null)"
    [[ -n "$confs" ]] || return 1
    label="$(slug "$(git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null)")"
    conf="$(grep -F "/$label." <<<"$confs" | head -1)"
    [[ -n "$conf" ]] || conf="$(xargs -r ls -t <<<"$confs" 2>/dev/null | head -1)"
    name="$(grep -m1 -oP 'server_name \K[^ ;]+' "$conf")" || return 1
    if grep -q 'listen 443' "$conf"; then printf 'https://%s' "$name"; else printf 'http://%s' "$name"; fi
}

# lerd writes APP_URL once, and does not always rewrite it after a rename.
sync_app_url() {
    local dir="$1" url
    url="$(lerd_url "$dir")" || return 0
    [[ "$(env_value "$dir/.env" APP_URL)" == "$url" ]] || set_env_value "$dir/.env" APP_URL "$url"
}

# WorkOS only redirects to a URI it has on record, which for a worktree is the
# project's wildcard. A redirect URL written out in full (rather than built from
# ${APP_URL}) would send every login back to the main clone, so its host follows.
sync_redirect_host() {
    local file="$1" url redirect pattern='^https?://[^/]+(/.*)?$'
    url="$(env_value "$file" APP_URL)"
    redirect="$(env_value "$file" WORKOS_REDIRECT_URL)"
    [[ -n "$url" && "$redirect" =~ $pattern ]] || return 0
    [[ "$redirect" == "$url${BASH_REMATCH[1]}" ]] || set_env_value "$file" WORKOS_REDIRECT_URL "$url${BASH_REMATCH[1]}"
}

artisan_if_available() {
    local dir="$1" command="$2"; shift 2
    ( cd "$dir" && php artisan "$command" --help ) >/dev/null 2>&1 || return 0
    ( cd "$dir" && php artisan "$command" "$@" ) >>"$LOG" 2>&1
}

npm_run_if_available() {
    local dir="$1" script="$2"
    [[ -f "$dir/package.json" ]] || return 0
    python3 -c 'import json,sys; sys.exit(0 if sys.argv[2] in json.load(open(sys.argv[1])).get("scripts",{}) else 1)' \
        "$dir/package.json" "$script" 2>/dev/null || return 0
    ( cd "$dir" && npm run "$script" ) >>"$LOG" 2>&1
}

find_dump() {
    local dir="$1" main="$2" candidate
    for candidate in "$dir/$DUMP_RELATIVE" "$main/$DUMP_RELATIVE"; do
        [[ -s "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    done
    return 1
}

database_is_empty() {
    local connection="$1" db="$2" count
    if [[ "$connection" == sqlite ]]; then [[ ! -s "$db" ]]; return; fi
    count="$(mysql_run -N -e "select count(*) from information_schema.tables where table_schema='$db'" 2>/dev/null)"
    [[ "${count:-0}" -eq 0 ]]
}

# Only a database in this script's per-branch naming scheme is ever dropped: never
# the main clone's, never one under another name.
droppable_database() {
    local db="$1" main="$2" base
    [[ -n "$db" && -n "$main" ]] || return 1
    base="$(env_value "$main/.env" DB_DATABASE)"
    [[ -n "$base" && "$db" != "$base" && "$db" == "${base}_"* ]]
}

migrate_fresh() { ( cd "$1" && php artisan migrate:fresh --seed --force ) >>"$LOG" 2>&1; }

# A dump can name the database it came from (USE, CREATE DATABASE) and carry the
# source server's GTID history; both are stripped so the import lands in this
# branch's database and can be repeated.
import_mysql_dump() {
    local dir="$1" dump="$2" db="$3" reader=cat
    if [[ -z "$dump" ]]; then
        log "no dump at $DUMP_RELATIVE: migrating fresh with seeders"
        migrate_fresh "$dir"; return
    fi
    [[ "$(file --mime-type -b "$dump")" == "application/gzip" ]] && reader=zcat
    log "importing $dump into $db"
    if "$reader" "$dump" \
        | sed -E -e '/^[[:space:]]*(USE|CREATE DATABASE|DROP DATABASE)[[:space:]]/I d' \
            -e '/^[[:space:]]*SET @@GLOBAL\.GTID_PURGED.*;[[:space:]]*$/I d' \
            -e '/^[[:space:]]*SET @@GLOBAL\.GTID_PURGED/I,/;[[:space:]]*$/ d' \
        | mysql_run "$db" 2>>"$LOG"; then
        ( cd "$dir" && php artisan migrate --force ) >>"$LOG" 2>&1
        log "imported $dump into $db"
    else
        log "import of $dump failed: falling back to a fresh migration"
        migrate_fresh "$dir"
    fi
}

import_sqlite_dump() {
    local dir="$1" dump="$2" file="$3" kind
    mkdir -p "$(dirname "$file")"
    if [[ -z "$dump" ]]; then
        log "no dump at $DUMP_RELATIVE: migrating fresh with seeders"
        : >"$file"; migrate_fresh "$dir"; return
    fi
    kind="$(file --mime-type -b "$dump")"
    case "$kind" in
        application/gzip) zcat "$dump" >"$file" 2>>"$LOG" ;;
        application/vnd.sqlite3) cp "$dump" "$file" ;;
        *) log "dump $dump is $kind, not a sqlite database: migrating fresh instead"
           : >"$file"; migrate_fresh "$dir"; return ;;
    esac
    ( cd "$dir" && php artisan migrate --force ) >>"$LOG" 2>&1
    log "imported $dump into $file"
}

provision() {
    local dir="$1" lock state main branch connection db base_db db_host url dump
    state="$(state_file "$dir")"
    lock="$STATE_DIR/$(digest "$dir").lock"
    mkdir "$lock" 2>/dev/null || { log "skip $dir: provision already in flight"; return 0; }
    trap 'rmdir "$lock" 2>/dev/null' RETURN

    main="$(main_clone "$dir")"
    [[ -n "$main" && -f "$main/.env" ]] || { log "skip $dir: no main clone .env"; return 1; }
    branch="$(current_branch "$dir")"
    [[ -n "$branch" && "$branch" != HEAD ]] || branch="$(basename "$dir")"

    log "waiting for lerd's own setup of the worktree"
    lerd_wait "$dir" || log "lerd's setup did not finish cleanly (see $LOG): carrying on"
    [[ -f "$dir/.env" ]] || { log "lerd wrote no .env for $dir: copying the main clone's"; cp "$main/.env" "$dir/.env"; }
    restore_lockfiles "$dir"

    # Which database this worktree gets depends on what the project runs on. Only
    # lerd's MySQL and sqlite are handled; anything else is left alone, since a
    # wrong guess here writes to a database the project does use.
    connection="$(env_value "$main/.env" DB_CONNECTION)"; [[ -n "$connection" ]] || connection=mysql
    db_host="$(env_value "$main/.env" DB_HOST)"
    db="$([[ -f "$state" ]] && env_value "$state" DB)"
    case "$connection" in
        mysql|mariadb)
            if [[ ! "$db_host" =~ ^(lerd-mysql|lerd-mariadb|127\.0\.0\.1|localhost|)$ ]]; then
                log "$dir: DB_HOST=$db_host is not lerd's: leaving the database alone"; db=""
            else
                base_db="$(env_value "$main/.env" DB_DATABASE)"; [[ -n "$base_db" ]] || base_db=laravel
                [[ -n "$db" ]] || db="$(printf '%s_%s' "$base_db" "$(slug "$branch" | tr '-' '_')" | cut -c1-64)"
            fi ;;
        sqlite) db="$dir/database/database.sqlite" ;;
        *) log "$dir: DB_CONNECTION=$connection is not handled, leaving the database alone"; db="" ;;
    esac

    printf 'BRANCH=%s\nCONNECTION=%s\nDB=%s\nPATH_=%s\nMAIN=%s\nSTATUS=provisioning\n' \
        "$branch" "$connection" "$db" "$dir" "$main" >"$state"
    log "provisioning $dir ($connection ${db:-none})"

    [[ -n "$db" ]] && set_env_value "$dir/.env" DB_DATABASE "$db"
    sync_app_url "$dir"
    sync_redirect_host "$dir/.env"

    log "installing composer dependencies"
    ( cd "$dir" && composer install --no-interaction --quiet ) >>"$LOG" 2>&1
    if [[ -f "$dir/package.json" ]]; then
        log "installing npm dependencies"
        ( cd "$dir" && { npm ci --silent || npm install --silent; } ) >>"$LOG" 2>&1
    fi

    if [[ -n "$db" ]]; then
        dump="$(find_dump "$dir" "$main")" || dump=""
        if [[ -n "$dump" ]] && ! database_is_empty "$connection" "$db" && droppable_database "$db" "$main"; then
            log "dropping database $db to import the dump again"
            mysql_run -e "DROP DATABASE IF EXISTS \`$db\`" >>"$LOG" 2>&1
        fi
        [[ "$connection" == sqlite ]] || mysql_run -e "CREATE DATABASE IF NOT EXISTS \`$db\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci" >>"$LOG" 2>&1
        if database_is_empty "$connection" "$db"; then
            case "$connection" in
                mysql|mariadb) import_mysql_dump "$dir" "$dump" "$db" ;;
                sqlite) import_sqlite_dump "$dir" "$dump" "$db" ;;
            esac
        else
            log "database $db already has content: leaving it alone"
        fi
    fi

    artisan_if_available "$dir" wayfinder:generate --with-form
    log "building assets"
    npm_run_if_available "$dir" build
    ( cd "$dir" && php artisan config:clear ) >>"$LOG" 2>&1

    url="$(env_value "$dir/.env" APP_URL)"
    set_env_value "$state" URL "$url"
    if curl -sk -o /dev/null -w '%{http_code}' "$url" | grep -qE '^(200|30[0-9])$'; then
        sed -i 's/^STATUS=.*/STATUS=ready/' "$state"
        log "ready $url"
    else
        sed -i 's/^STATUS=.*/STATUS=failed/' "$state"
        log "FAILED $url - see $LOG"
    fi
}

# Worktree paths whose every live T3 thread is settled. This reads T3's private
# schema, so it fails closed: any surprise yields nothing and the reap does nothing.
settled_worktrees() {
    local db
    for db in "$HOME/.t3/userdata/statev2.sqlite" "$HOME/.t3/userdata/state.sqlite"; do
        [[ -f "$db" ]] && break
    done
    [[ -f "$db" ]] || return 0
    python3 - "$db" <<'PY' 2>/dev/null
import sqlite3, sys
try:
    con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
    columns = {r[1] for r in con.execute("pragma table_info(projection_threads)")}
    if not {"settled_at", "worktree_path", "deleted_at"}.issubset(columns):
        sys.exit(0)
    rows = con.execute(
        "select distinct worktree_path from projection_threads "
        "where settled_at is not null and worktree_path is not null and deleted_at is null "
        "and worktree_path not in (select worktree_path from projection_threads "
        "  where settled_at is null and worktree_path is not null and deleted_at is null)"
    ).fetchall()
except Exception:
    sys.exit(0)
for (path,) in rows:
    if path:
        print(path)
PY
}

# Safe only when nothing in the worktree is missing from the remote.
safe_to_delete() {
    local dir="$1" base
    git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
    [[ -z "$(git -C "$dir" status --porcelain)" ]] || { log "keep $dir: uncommitted or untracked files"; return 1; }
    if git -C "$dir" rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
        [[ -z "$(git -C "$dir" log '@{u}..HEAD' --oneline)" ]] || { log "keep $dir: unpushed commits"; return 1; }
        return 0
    fi
    base="$(git -C "$dir" symbolic-ref -q --short refs/remotes/origin/HEAD)"; [[ -n "$base" ]] || base=origin/main
    git -C "$dir" rev-parse --verify -q "$base" >/dev/null || { log "keep $dir: no upstream and no $base to compare"; return 1; }
    [[ -z "$(git -C "$dir" log "$base..HEAD" --oneline)" ]] || { log "keep $dir: no upstream and commits not on $base"; return 1; }
}

drop_database_of() {
    local state="$1" db main connection
    db="$(env_value "$state" DB)"; main="$(env_value "$state" MAIN)"; connection="$(env_value "$state" CONNECTION)"
    [[ "$connection" == sqlite || -z "$db" ]] && return 0   # a sqlite file goes with the worktree
    if droppable_database "$db" "$main"; then
        mysql_run -e "DROP DATABASE IF EXISTS \`$db\`" >>"$LOG" 2>&1 && log "dropped database $db"
    else
        log "kept database $db: outside the per-branch naming scheme"
    fi
}

# Remove one worktree (when safe) and its database. lerd drops the site by itself.
teardown() {
    local dir="$1" dry="${2:-}" state main=""
    state="$(state_file "$dir")"
    if [[ -d "$dir" ]]; then
        main="$(main_clone "$dir")"
        safe_to_delete "$dir" || return 1
    fi
    [[ -d "$dir" || -f "$state" ]] || return 1
    if [[ -n "$dry" ]]; then
        printf 'would reap %s\n  database: %s\n' "$dir" "$([[ -f "$state" ]] && env_value "$state" DB || echo none)"
        return 1
    fi
    if [[ -d "$dir" ]] && { [[ -z "$main" ]] || ! git -C "$main" worktree remove "$dir" >>"$LOG" 2>&1; }; then
        log "keep $dir: git worktree remove failed"; return 1
    fi
    [[ -f "$state" ]] && drop_database_of "$state"
    rm -f "$state"
    log "reaped $dir"
}

reap() {
    local current="${1:-}" dry="${2:-}" dir
    while read -r dir; do
        [[ -n "$dir" && "$dir" == "$WORKTREE_ROOT"/* && "$dir" != "$current" ]] || continue
        teardown "$dir" "$dry"
    done < <(settled_worktrees)
    return 0
}

# Worktrees removed some other way (T3 deleting the thread, git worktree remove):
# drop their databases and forget them, and let git forget them too.
prune() {
    local state dir main
    for state in "$STATE_DIR"/*.env; do
        [[ -f "$state" ]] || continue
        dir="$(env_value "$state" PATH_)"
        [[ -n "$dir" && ! -d "$dir" ]] || continue
        drop_database_of "$state"
        main="$(env_value "$state" MAIN)"
        [[ -n "$main" && -d "$main" ]] && git -C "$main" worktree prune >>"$LOG" 2>&1
        rm -f "$state"
        log "pruned $dir (worktree gone)"
    done
}

# Keep APP_URL on the host lerd serves the worktree on (branch renames move it), and
# a redirect URL written out in full along with it.
sync_all_redirects() {
    local state dir
    for state in "$STATE_DIR"/*.env; do
        [[ -f "$state" ]] || continue
        dir="$(env_value "$state" PATH_)"
        [[ -f "$dir/.env" ]] || continue
        sync_app_url "$dir"
        sync_redirect_host "$dir/.env"
        set_env_value "$state" URL "$(env_value "$dir/.env" APP_URL)"
    done
}

hook_path() {
    python3 -c '
import json, sys
try:
    payload = json.load(sys.stdin)
except Exception:
    payload = {}
for key in ("worktree_path", "worktreePath", "worktree", "path", "cwd"):
    value = payload.get(key)
    if isinstance(value, dict):
        value = value.get("path")
    if isinstance(value, str) and value:
        print(value)
        break
' 2>/dev/null
}

case "${1:-}" in
    --setup)
        target="${T3CODE_WORKTREE_PATH:-$PWD}"
        ECHO_LOG=1
        if ! qualifies "$target"; then
            echo "Not a Laravel worktree of a lerd site under $WORKTREE_ROOT: nothing to set up."
            exit 0
        fi
        wait_for_branch "$target"
        provision "$target"
        state="$(state_file "$target")"
        [[ "$(env_value "$state" STATUS)" == ready ]] || { echo "Setup failed, see $LOG"; exit 1; }
        ;;
    --context)
        target="$(hook_path)"; [[ -n "$target" ]] || target="$PWD"
        state="$(state_file "$target")"
        [[ -f "$state" ]] || exit 0
        url="$(env_value "$target/.env" APP_URL)"; [[ -n "$url" ]] || url="$(env_value "$state" URL)"
        [[ -n "$url" ]] || exit 0
        case "$(env_value "$state" STATUS)" in
            ready) printf 'This worktree is served at %s on this machine (database %s). Use it to check changes in a browser.\n' "$url" "$(env_value "$state" DB)" ;;
            failed) printf "This worktree's site %s failed to provision; see %s.\n" "$url" "$LOG" ;;
            *) printf 'This worktree is being provisioned at %s.\n' "$url" ;;
        esac
        ;;
    --hook-end)
        target="$(hook_path)"; [[ -n "$target" ]] || target="$PWD"
        [[ "$target" == "$WORKTREE_ROOT"/* ]] || exit 0
        nohup "$0" --sweep-all >/dev/null 2>&1 &
        ;;
    --hook-remove)
        target="$(hook_path)"
        [[ -n "$target" && "$target" == "$WORKTREE_ROOT"/* ]] || exit 0
        nohup "$0" --prune >/dev/null 2>&1 &
        ;;
    --sweep-all)
        cd / || exit 0
        lock="$STATE_DIR/sweep-all.lock"
        mkdir "$lock" 2>/dev/null || exit 0
        trap 'rmdir "$lock" 2>/dev/null' EXIT
        reap ""
        prune
        sync_all_redirects
        ;;
    --reap) reap "$PWD" "${2:-}" ;;
    --prune) prune ;;
    --status)
        state="$(state_file "$PWD")"
        [[ -f "$state" ]] && cat "$state" || echo "no site for $PWD"
        ;;
    "") provision "$PWD" ;;
    *) echo "unknown option: $1" >&2; exit 1 ;;
esac
