#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-$PROJECT_ROOT/.env}"

log()  { printf '[%s] %s\n' "$(date -Is)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date -Is)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date -Is)" "$*" >&2; exit 1; }

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run with sudo/root: sudo $0"
}

load_config() {
  [[ -f "$ENV_FILE" ]] || die "Missing $ENV_FILE. Copy .env.pangolin.example to .env and configure it."
  chmod 600 "$ENV_FILE" 2>/dev/null || true
  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a
  : "${DOMAIN:=}"
  : "${EMAIL:=}"
  : "${PROFILE:=basic}"
  : "${ENABLE_CROWDSEC:=false}"
  : "${INSTALL_DIR:=/opt/pangolin}"
  : "${BACKUP_DIR:=/opt/pangolin-backups}"
  : "${WORK_DIR:=/var/tmp/pangolin-vps-birth-n-nurture}"
  [[ "$INSTALL_DIR" == /* && "$INSTALL_DIR" != / && "$INSTALL_DIR" != /root && "$INSTALL_DIR" != /home ]] || die "Unsafe INSTALL_DIR: $INSTALL_DIR"
  [[ "$BACKUP_DIR" == /* && "$BACKUP_DIR" != / ]] || die "Unsafe BACKUP_DIR: $BACKUP_DIR"
  [[ "$WORK_DIR" == /* && "$WORK_DIR" != / ]] || die "Unsafe WORK_DIR: $WORK_DIR"
}

validate_config() {
  [[ -n "$DOMAIN" ]] || die "DOMAIN is required in .env"
  [[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]] || die "DOMAIN contains invalid characters"
  [[ "$DOMAIN" != .* && "$DOMAIN" != *..* && "$DOMAIN" != *. ]] || die "DOMAIN is malformed"
  [[ -n "$EMAIL" && "$EMAIL" == *@*.* ]] || die "EMAIL must be a valid-looking email address"
  case "$PROFILE" in basic|plus) ;; *) die "PROFILE must be basic or plus" ;; esac
  case "$ENABLE_CROWDSEC" in true|false) ;; *) die "ENABLE_CROWDSEC must be true or false" ;; esac
}

confirm() {
  local prompt="${1:-Continue?}"
  local answer
  read -r -p "$prompt [y/N] " answer
  [[ "$answer" =~ ^([yY]|[yY][eE][sS])$ ]]
}

require_tools() {
  command -v curl >/dev/null 2>&1 || die "curl is required"
  command -v tar >/dev/null 2>&1 || die "tar is required"
  command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"
}

compose_cmd() {
  if docker compose version >/dev/null 2>&1; then docker compose "$@"
  elif command -v docker-compose >/dev/null 2>&1; then docker-compose "$@"
  else die "Docker Compose is unavailable"
  fi
}

find_compose_file() {
  local candidate
  for candidate in docker-compose.yml compose.yml docker-compose.yaml compose.yaml; do
    if [[ -f "$INSTALL_DIR/$candidate" ]]; then printf '%s' "$INSTALL_DIR/$candidate"; return 0; fi
  done
  return 1
}

ensure_install() {
  [[ -d "$INSTALL_DIR" ]] || die "Pangolin install directory not found: $INSTALL_DIR"
  find_compose_file >/dev/null || die "No Compose file found in $INSTALL_DIR"
  command -v docker >/dev/null 2>&1 || die "Docker is not installed"
}

get_dashboard_domain() {
  # Official default. Custom dashboard domains are confirmed by operator.
  printf 'pangolin.%s' "$DOMAIN"
}
