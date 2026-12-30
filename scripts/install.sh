#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
require_root; load_config; validate_config; require_tools

if [[ -d "$INSTALL_DIR" ]] && find "$INSTALL_DIR" -maxdepth 1 \( -name docker-compose.yml -o -name compose.yml -o -name docker-compose.yaml -o -name compose.yaml \) -print -quit | grep -q .; then
  die "An existing Pangolin Compose deployment was found at $INSTALL_DIR. Use the official installer's existing-install flow or update.sh; refusing to overwrite."
fi

mkdir -p "$WORK_DIR"; chmod 700 "$WORK_DIR"
installer="$WORK_DIR/installer"
log "Downloading Pangolin's official installer script"
curl --fail --show-error --silent --location --proto '=https' --tlsv1.2 \
  https://static.pangolin.net/get-installer.sh -o "$installer"
chmod 700 "$installer"
[[ -s "$installer" ]] || die "Installer download is empty"

crowdsec=false
if [[ "$PROFILE" == plus || "$ENABLE_CROWDSEC" == true ]]; then crowdsec=true; fi
if [[ "$PROFILE" == basic && "$ENABLE_CROWDSEC" == true ]]; then warn "ENABLE_CROWDSEC=true overrides the basic profile; CrowdSec will be enabled."; fi

cat <<SUMMARY

Pangolin VPS deployment
-----------------------
Profile:          $PROFILE
CrowdSec:         $crowdsec
Base domain:      $DOMAIN
Email:            $EMAIL
Install target:   $INSTALL_DIR
Dashboard hint:   $(get_dashboard_domain)

The official installer is interactive. Enter the domain and email above
when prompted. Confirm the install directory as $INSTALL_DIR.
SUMMARY

if [[ "$crowdsec" == true ]]; then
  log "Pangolin+ selected: invoking official installer with --crowdsec"
  installer_args=(--crowdsec)
else
  log "Basic Pangolin selected"
  installer_args=()
fi

confirm "Run the official Pangolin installer now?" || die "Installation cancelled"


# Execute the bootstrap script to download the actual installer binary.
cd "$(dirname "$installer")"
"$installer"

# Execute the actual Pangolin installer.
installer_bin="$WORK_DIR/installer"

[[ -s "$installer_bin" && -x "$installer_bin" ]] ||
  die "Pangolin installer binary missing or not executable: $installer_bin"

log "Launching Pangolin installer binary"
"$installer_bin" "${installer_args[@]}"

if [[ -d "$INSTALL_DIR" ]]; then
  log "Installer returned. Checking deployment directory and setup instructions."
  if command -v docker >/dev/null 2>&1 && find_compose_file >/dev/null 2>&1; then
    compose_file="$(find_compose_file)"
    log "Compose file detected: $compose_file"
    log "Pangolin containers (if started by installer):"
    (cd "$INSTALL_DIR" && compose_cmd ps) || true
    printf '\nInitial setup URL: https://%s/auth/initial-setup\n' "$(get_dashboard_domain)"
    printf '\nSetup token (inspect and copy it securely):\n'
    (cd "$INSTALL_DIR" && compose_cmd logs --no-color pangolin 2>&1 | grep -i -A 3 -B 2 'setup token' | tail -n 12) || warn "Could not extract token automatically. Run: cd '$INSTALL_DIR' && docker compose logs pangolin"
  else
    warn "Could not verify Compose deployment. Review official installer output."
  fi
else
  warn "Install target not found at $INSTALL_DIR. The official installer may have used another path; update INSTALL_DIR in .env."
fi
