#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
require_root; load_config; require_tools

mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
mapfile -t backups < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'pangolin-*.tar.gz' -printf '%f\n' | sort -r)
((${#backups[@]} > 0)) || die "No backups found in $BACKUP_DIR"
printf 'Available backups:\n'
for i in "${!backups[@]}"; do printf '  [%d] %s\n' "$i" "${backups[$i]}"; done
read -r -p 'Select backup number: ' selection
[[ "$selection" =~ ^[0-9]+$ ]] || die "Invalid selection"
(( selection < ${#backups[@]} )) || die "Selection out of range"
archive="$BACKUP_DIR/${backups[$selection]}"
[[ -f "$archive.sha256" ]] || die "Missing checksum file: $archive.sha256"
(cd "$BACKUP_DIR" && sha256sum -c "${backups[$selection]}.sha256") || die "Backup checksum validation failed"

stage="$(mktemp -d "$WORK_DIR-restore.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/extract"
tar -tzf "$archive" | awk -F/ 'NF {print $1}' | sort -u > "$stage/topdirs"
[[ "$(wc -l < "$stage/topdirs")" -eq 1 ]] || die "Backup archive must contain exactly one top-level directory"
archive_root="$(cat "$stage/topdirs")"
[[ "$archive_root" == "$(basename "$INSTALL_DIR")" ]] || die "Backup directory name ($archive_root) does not match INSTALL_DIR basename ($(basename "$INSTALL_DIR"))"
tar -xzpf "$archive" -C "$stage/extract"

if [[ -d "$INSTALL_DIR" ]]; then
  if find "$INSTALL_DIR" -maxdepth 1 \( -name docker-compose.yml -o -name compose.yml -o -name docker-compose.yaml -o -name compose.yaml \) -print -quit | grep -q .; then
    (cd "$INSTALL_DIR" && compose_cmd down) || warn "Could not stop current stack"
  fi
  safety="$BACKUP_DIR/pre-restore-$(date +%Y%m%d-%H%M%S).tar.gz"
  log "Creating safety copy of current install after stopping services: $safety"
  tar --acls --xattrs -czpf "$safety" -C "$(dirname "$INSTALL_DIR")" "$(basename "$INSTALL_DIR")"
  chmod 600 "$safety"
fi

if [[ "${1:-}" != --yes ]]; then
  confirm "RESTORE IS DESTRUCTIVE. Replace $INSTALL_DIR with ${backups[$selection]}?" || die "Restore cancelled"
fi
rm -rf -- "$INSTALL_DIR"
mkdir -p "$(dirname "$INSTALL_DIR")"
cp -a "$stage/extract/$archive_root" "$INSTALL_DIR"
log "Restore files copied. Starting services if Compose is present."
if find_compose_file >/dev/null 2>&1; then (cd "$INSTALL_DIR" && compose_cmd up -d); else warn "No Compose file found after restore; inspect archive manually."; fi
log "Restore operation completed. Verify the dashboard, DB, resources, and tunnels."
