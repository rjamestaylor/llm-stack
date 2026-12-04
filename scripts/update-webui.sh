#!/bin/bash
# Update Open WebUI safely: back up data, pull, recreate, health-check, roll back on failure
#
# Usage: update-webui.sh update [--scheduled]   Update if a newer :main image exists
#        update-webui.sh check                  Compare local and registry image
#        update-webui.sh rollback [--yes]       Restore the previous image + last backup
#        update-webui.sh schedule on|off|status Weekly unattended update via launchd
#
# --scheduled is used by the launchd job: no prompts, macOS notification with the result.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

COMPOSE=(docker compose -f "$REPO_DIR/docker/docker-compose-webui.yml")
PREVIOUS_TAG="open-webui:previous"          # local-only tag for rollback
BACKUP_ROOT="$HOME/.open-webui-backups"
KEEP_BACKUPS=4
HEALTH_TIMEOUT=300                          # seconds; first boot runs DB migrations
SCHEDULE_LABEL="com.robot.gollm.webui-update"
SCHEDULE_WEEKDAY=0                          # Sunday (launchd: 0 = Sunday)
SCHEDULE_HOUR=4
SCHEDULE_LOG="$HOME/Library/Logs/gollm-webui-update.log"

SCHEDULED=false
YES=false
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --scheduled) SCHEDULED=true ;;
        --yes|-y)    YES=true ;;
        *)           ARGS+=("$arg") ;;
    esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"

# No color codes in the launchd log
if [[ ! -t 1 ]]; then G=; B=; Y=; R=; BOLD=; D=; NC=; fi

stamp() { $SCHEDULED && date '+[%Y-%m-%d %H:%M:%S] ' || true; }
info()  { echo -e "$(stamp)${B}→${NC} $*"; }
ok()    { echo -e "$(stamp)${G}✓${NC} $*"; }
warn()  { echo -e "$(stamp)${Y}⚠${NC} $*"; }

notify() {
    $SCHEDULED || return 0
    osascript -e "display notification \"$1\" with title \"Open WebUI update\"" 2>/dev/null || true
}

fail() {
    echo -e "$(stamp)${R}Error:${NC} $*" >&2
    notify "$*"
    exit 1
}

# ── Helpers ───────────────────────────────────────────────────────────────────
webui_volume() {
    docker volume ls -q --filter label=com.docker.compose.volume=open-webui-data | head -1 || true
}

webui_is_running() {
    [[ "$(docker inspect -f '{{.State.Running}}' open-webui 2>/dev/null)" == "true" ]]
}

image_id() {
    docker image inspect -f '{{.Id}}' "$1" 2>/dev/null || true
}

# Open WebUI release version baked into an image (e.g. 0.12.3)
image_version() {
    [[ -n "$(image_id "$1")" ]] || return 0
    docker run --rm --pull never --entrypoint sh "$1" -c 'grep -m1 "\"version\"" /app/package.json' 2>/dev/null \
      | cut -d'"' -f4 || true
}

latest_backup() {
    ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | sort | tail -1 | sed 's:/$::' || true
}

wait_healthy() {
    local waited=0 state
    while (( waited < HEALTH_TIMEOUT )); do
        state=$(docker inspect -f '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{end}}' open-webui 2>/dev/null || echo "missing/")
        case "$state" in
            running/healthy) return 0 ;;
            running/unhealthy|exited/*|dead/*|missing/*) warn "Container state: $state"; return 1 ;;
        esac
        sleep 5
        waited=$((waited + 5))
    done
    warn "Not healthy after ${HEALTH_TIMEOUT}s (state: $state)"
    return 1
}

# Back up the data volume (minus the re-downloadable model cache) with WebUI stopped,
# so SQLite's WAL is checkpointed. Prints the backup directory.
backup_data() {
    local volume="$1" image="$2" dest
    dest="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$dest"
    docker run --rm -v "$volume":/data:ro -v "$dest":/backup alpine:3 \
        tar -czf /backup/data.tgz -C /data --exclude=./cache . >&2
    echo "$(image_id "$image")" > "$dest/image-id"
    echo "$(image_version "$image")" > "$dest/version"

    # Retention
    ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | sort -r | tail -n +$((KEEP_BACKUPS + 1)) \
      | while IFS= read -r old; do rm -rf "$old"; done
    echo "$dest"
}

restore_data() {
    local volume="$1" src="$2"
    [[ -f "$src/data.tgz" ]] || fail "No data.tgz in $src"
    docker run --rm -v "$volume":/data -v "$src":/backup:ro alpine:3 sh -c \
        'find /data -mindepth 1 -maxdepth 1 ! -name cache -exec rm -rf {} + && tar -xzf /backup/data.tgz -C /data'
}

# Put the :previous image and a backup back in place, then start WebUI
restore_previous() {
    local volume="$1" src="$2"
    [[ -n "$(image_id "$PREVIOUS_TAG")" ]] || fail "No $PREVIOUS_TAG image to roll back to"
    info "Stopping Open WebUI…"
    "${COMPOSE[@]}" stop open-webui
    info "Restoring data from ${src}…"
    restore_data "$volume" "$src"
    docker tag "$PREVIOUS_TAG" "$WEBUI_IMAGE"
    info "Starting previous image…"
    "${COMPOSE[@]}" up -d || true   # health is judged below, not by compose
    wait_healthy
}

# ── Commands ──────────────────────────────────────────────────────────────────
cmd_check() {
    docker info > /dev/null 2>&1 || fail "Docker is not running"
    local local_d remote_d
    local_d=$(webui_local_digest)
    remote_d=$(webui_remote_digest 0)
    echo -e "  Local:    ${D}${local_d:-none}${NC}  $(image_version "$WEBUI_IMAGE")"
    echo -e "  Registry: ${D}${remote_d:-unreachable}${NC}"
    if [[ -z "$remote_d" ]]; then
        warn "Couldn't reach GHCR"
    elif [[ "$local_d" == "$remote_d" ]]; then
        ok "Open WebUI image is up to date"
    else
        warn "Update available — run: gollm webui update"
    fi
}

cmd_update() {
    docker info > /dev/null 2>&1 || fail "Docker is not running — update skipped"
    local volume; volume=$(webui_volume)
    [[ -n "$volume" ]] || fail "Open WebUI data volume not found"

    local remote_d; remote_d=$(webui_remote_digest 0)
    if [[ -n "$remote_d" && "$remote_d" == "$(webui_local_digest)" ]]; then
        ok "Open WebUI is already up to date ($(image_version "$WEBUI_IMAGE"))"
        return 0
    fi

    local old_id old_version
    old_id=$(image_id "$WEBUI_IMAGE")
    old_version=$(image_version "$WEBUI_IMAGE")

    info "Pulling ${WEBUI_IMAGE}…"
    "${COMPOSE[@]}" pull open-webui || fail "Pull failed — nothing changed"

    local new_id new_version
    new_id=$(image_id "$WEBUI_IMAGE")
    if [[ "$new_id" == "$old_id" ]]; then
        ok "Open WebUI is already up to date ($old_version)"
        return 0
    fi
    new_version=$(image_version "$WEBUI_IMAGE")
    info "New image: ${old_version:-?} → ${BOLD}${new_version:-?}${NC}"

    # Keep the outgoing image for rollback; drop the one it replaces
    local old_previous; old_previous=$(image_id "$PREVIOUS_TAG")
    if [[ -n "$old_id" ]]; then
        docker tag "$old_id" "$PREVIOUS_TAG"
        if [[ -n "$old_previous" && "$old_previous" != "$old_id" ]]; then
            docker rmi "$old_previous" > /dev/null 2>&1 || true
        fi
    fi

    local was_running=false
    webui_is_running && was_running=true

    $was_running && { info "Stopping Open WebUI for backup…"; "${COMPOSE[@]}" stop open-webui; }
    info "Backing up data…"
    local backup
    backup=$(backup_data "$volume" "$PREVIOUS_TAG") || fail "Backup failed — old container left stopped; start with: gollm webui start"
    ok "Backup: $backup"

    if ! $was_running; then
        ok "Image updated to ${new_version:-?}; WebUI was stopped, so it will run on next: gollm webui start"
        notify "Image updated to ${new_version:-?} (WebUI not running)"
        return 0
    fi

    info "Recreating container…"
    # compose blocks on tool-importer's service_healthy dependency and exits non-zero
    # if WebUI never gets healthy; let wait_healthy make that call so rollback can run
    "${COMPOSE[@]}" up -d || true
    info "Waiting for health check (up to ${HEALTH_TIMEOUT}s)…"
    if wait_healthy; then
        ok "Open WebUI updated: ${old_version:-?} → ${new_version:-?}"
        notify "Updated ${old_version:-?} → ${new_version:-?}"
        return 0
    fi

    warn "New version failed its health check — rolling back"
    docker logs --tail 30 open-webui 2>&1 | sed 's/^/    /' || true
    if [[ -n "$old_id" ]] && restore_previous "$volume" "$backup"; then
        fail "Update to ${new_version:-?} failed health check; rolled back to ${old_version:-?}"
    fi
    fail "Update failed AND rollback failed — check: docker logs open-webui"
}

cmd_rollback() {
    docker info > /dev/null 2>&1 || fail "Docker is not running"
    local volume backup prev_id
    volume=$(webui_volume)
    backup=$(latest_backup)
    prev_id=$(image_id "$PREVIOUS_TAG")
    [[ -n "$prev_id" ]] || fail "No $PREVIOUS_TAG image — nothing to roll back to"
    [[ -n "$backup" ]] || fail "No backups in $BACKUP_ROOT"

    if [[ "$(cat "$backup/image-id" 2>/dev/null)" != "$prev_id" ]]; then
        warn "Latest backup was not taken from the $PREVIOUS_TAG image — data may not match"
    fi
    echo -e "Roll back to ${BOLD}$(cat "$backup/version" 2>/dev/null || echo '?')${NC}, restoring data from $(basename "$backup")."
    warn "Chats and settings changed since that backup will be lost."
    if ! $YES; then
        read -rp "Continue? [y/N] " confirm
        [[ "${confirm:-N}" =~ ^[Yy]$ ]] || { echo "Cancelled."; return 0; }
    fi
    restore_previous "$volume" "$backup" || fail "Rollback finished but WebUI is not healthy — check: docker logs open-webui"
    ok "Rolled back. The next update will pull the latest :main again."
}

cmd_schedule() {
    local action="${1:-status}"
    local domain="gui/$(id -u)"
    case "$action" in
        on)
            mkdir -p "$(dirname "$WEBUI_SCHEDULE_PLIST")" "$(dirname "$SCHEDULE_LOG")"
            cat > "$WEBUI_SCHEDULE_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$SCHEDULE_LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$SCRIPT_DIR/update-webui.sh</string>
        <string>update</string>
        <string>--scheduled</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Weekday</key>
        <integer>$SCHEDULE_WEEKDAY</integer>
        <key>Hour</key>
        <integer>$SCHEDULE_HOUR</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
    <key>StandardOutPath</key>
    <string>$SCHEDULE_LOG</string>
    <key>StandardErrorPath</key>
    <string>$SCHEDULE_LOG</string>
</dict>
</plist>
EOF
            launchctl bootout "$domain/$SCHEDULE_LABEL" 2>/dev/null || true
            launchctl bootstrap "$domain" "$WEBUI_SCHEDULE_PLIST"
            ok "Weekly update scheduled: Sundays at $(printf '%02d' "$SCHEDULE_HOUR"):00 (runs on wake if asleep)"
            echo -e "  ${D}Log: $SCHEDULE_LOG${NC}"
            ;;
        off)
            launchctl bootout "$domain/$SCHEDULE_LABEL" 2>/dev/null || true
            rm -f "$WEBUI_SCHEDULE_PLIST"
            ok "Weekly update unscheduled"
            ;;
        status)
            if launchctl print "$domain/$SCHEDULE_LABEL" > /dev/null 2>&1; then
                ok "Weekly update on: Sundays at $(printf '%02d' "$SCHEDULE_HOUR"):00"
            else
                warn "Weekly update off — enable with: gollm webui schedule on"
            fi
            if [[ -s "$SCHEDULE_LOG" ]]; then
                echo -e "  ${D}Last log lines ($SCHEDULE_LOG):${NC}"
                tail -5 "$SCHEDULE_LOG" | sed 's/^/    /'
            fi
            ;;
        *) fail "Usage: gollm webui schedule on|off|status" ;;
    esac
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
CMD="${1:-update}"
shift || true
case "$CMD" in
    update)   cmd_update ;;
    check)    cmd_check ;;
    rollback) cmd_rollback ;;
    schedule) cmd_schedule "$@" ;;
    *)        fail "Usage: update-webui.sh update|check|rollback|schedule [on|off|status]" ;;
esac
