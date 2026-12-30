#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
require_root; load_config; require_tools; ensure_install

mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
timestamp="$(date +%Y%m%d-%H%M%S)"
backup="$BACKUP_DIR/pangolin-$timestamp.tar.gz"
was_running=false
if (cd "$INSTALL_DIR" && compose_cmd ps --status running -q 2>/dev/null | grep -q .); then was_running=true; fi

log "Stopping Pangolin Compose stack for a consistent full-directory backup"
(cd "$INSTALL_DIR" && compose_cmd down)
restart_stack() { if [[ "$was_running" == true ]]; then (cd "$INSTALL_DIR" && compose_cmd up -d) || warn "Could not restart stack after backup"; fi; }
trap restart_stack EXIT

parent="$(dirname "$INSTALL_DIR")"; base="$(basename "$INSTALL_DIR")"
tar --acls --xattrs -czpf "$backup" -C "$parent" "$base"
chmod 600 "$backup"
sha256sum "$backup" > "$backup.sha256"
chmod 600 "$backup.sha256"
log "Backup created: $backup"
log "SHA256: $(cut -d ' ' -f1 "$backup.sha256")"
