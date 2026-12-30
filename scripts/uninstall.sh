#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
require_root; load_config; ensure_install

cat <<EOF2
This operation stops the Pangolin Compose stack. It does not remove Docker,
firewall rules, DNS records, or the installation directory by default.
EOF2
confirm "Stop Pangolin services?" || die "Cancelled"
(cd "$INSTALL_DIR" && compose_cmd down)
if [[ "${1:-}" == --delete-data ]]; then
  warn "--delete-data will permanently remove $INSTALL_DIR"
  confirm "Permanently delete Pangolin configuration and data?" || die "Deletion cancelled"
  rm -rf -- "$INSTALL_DIR"
  log "Installation directory deleted"
else
  log "Services stopped; data retained at $INSTALL_DIR"
fi
