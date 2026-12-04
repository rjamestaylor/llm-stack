#!/bin/bash
# Shared constants and helpers for llm-stack scripts

# Colors — compact names (G/B/Y/R) plus verbose aliases (GREEN/BLUE/YELLOW/RED)
G='\033[0;32m';  GREEN="$G"
B='\033[0;34m';  BLUE="$B"
Y='\033[1;33m';  YELLOW="$Y"
R='\033[0;31m';  RED="$R"
BOLD='\033[1m'
D='\033[2m'
NC='\033[0m'

# Returns true if Ollama API is reachable (2-second timeout prevents hangs)
ollama_running() {
    curl -s --max-time 2 http://localhost:11434/api/tags > /dev/null 2>&1
}

# ── Open WebUI image ──────────────────────────────────────────────────────────
WEBUI_IMAGE="ghcr.io/open-webui/open-webui:main"
WEBUI_DIGEST_CACHE="$HOME/.cache/gollm/webui-remote-digest"
WEBUI_SCHEDULE_PLIST="$HOME/Library/LaunchAgents/com.robot.gollm.webui-update.plist"

# Registry digest the local :main tag was pulled as (empty if never pulled)
webui_local_digest() {
    docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$WEBUI_IMAGE" 2>/dev/null \
      | grep '^ghcr.io/open-webui/open-webui@' | head -1 | cut -d@ -f2 || true
}

# Current digest of :main on GHCR, cached for $1 minutes (default 720; 0 = refresh).
# Prints nothing if the registry can't be reached.
webui_remote_digest() {
    local max_age="${1:-720}" token digest
    if [[ "$max_age" -gt 0 && -s "$WEBUI_DIGEST_CACHE" \
          && -z "$(find "$WEBUI_DIGEST_CACHE" -mmin +"$max_age" 2>/dev/null)" ]]; then
        cat "$WEBUI_DIGEST_CACHE"
        return 0
    fi
    token=$(curl -fsS --max-time 5 "https://ghcr.io/token?scope=repository:open-webui/open-webui:pull" 2>/dev/null \
      | sed -n 's/.*"token":"\([^"]*\)".*/\1/p') || return 0
    [[ -z "$token" ]] && return 0
    digest=$(curl -fsSI --max-time 5 -H "Authorization: Bearer $token" \
      -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json' \
      https://ghcr.io/v2/open-webui/open-webui/manifests/main 2>/dev/null \
      | tr -d '\r' | awk -F': ' 'tolower($1)=="docker-content-digest" {print $2}') || return 0
    [[ -z "$digest" ]] && return 0
    mkdir -p "$(dirname "$WEBUI_DIGEST_CACHE")"
    echo "$digest" > "$WEBUI_DIGEST_CACHE"
    echo "$digest"
}
