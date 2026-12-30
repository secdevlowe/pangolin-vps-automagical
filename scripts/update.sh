#!/usr/bin/env bash
#
# pangolin-update.sh - automated, safe updater for a self-hosted Pangolin stack
#
# What it does:
#   1. Shows what you are running now
#   2. Backs up config/ (+ pg_dump if a PostgreSQL service is present) and docker-compose.yml
#   3. Looks up the latest STABLE releases (GitHub "latest" excludes pre-releases)
#      for Pangolin, Gerbil (relay), Traefik and Badger
#   4. Refuses major-version jumps unless you allow them (incremental upgrades preferred)
#   5. Updates image tags in docker-compose.yml and the Badger version in
#      config/traefik/traefik_config.yml
#   6. docker compose down -> pull -> up -d, waits for containers to be healthy
#   7. Rolls back compose file + config if startup fails
#
# Usage:
#   ./pangolin-update.sh [options]
#
# Options:
#   -d, --dir PATH            Directory containing docker-compose.yml (default: current dir)
#   -y, --yes                 Non-interactive (no prompts) - use this for cron
#       --dry-run             Show what would change, change nothing
#       --allow-major         Allow major-version bumps (e.g. 1.x -> 2.x)
#       --pangolin VERSION    Pin a specific Pangolin version (use to step through releases)
#       --gerbil VERSION      Pin a specific Gerbil/relay version
#       --traefik VERSION     Pin a specific Traefik version
#       --badger VERSION      Pin a specific Badger version
#       --no-rollback         Do not roll back automatically on failed startup
#       --keep N              Keep the newest N backups (default: 5)
#       --timeout SECONDS     Seconds to wait for healthy containers (default: 180)
#       --url URL             Optional dashboard URL to probe after startup
#   -h, --help                Show this help
#
# Environment:
#   GITHUB_TOKEN              Optional, avoids GitHub API rate limits
#   PANGOLIN_REPO / GERBIL_REPO / TRAEFIK_REPO / BADGER_REPO
#                             Override GitHub repos (defaults below)
#
# Cron example (Sundays 04:00, log to file):
#   0 4 * * 0  /opt/pangolin/pangolin-update.sh -d /opt/pangolin -y >> /var/log/pangolin-update.log 2>&1

set -Eeuo pipefail

# ----------------------------- defaults --------------------------------------
STACK_DIR="$(pwd)"
ASSUME_YES=false
DRY_RUN=false
ALLOW_MAJOR=false
AUTO_ROLLBACK=true
KEEP_BACKUPS=5
HEALTH_TIMEOUT=180
DASHBOARD_URL=""

PANGOLIN_REPO="${PANGOLIN_REPO:-fosrl/pangolin}"
GERBIL_REPO="${GERBIL_REPO:-fosrl/gerbil}"
TRAEFIK_REPO="${TRAEFIK_REPO:-traefik/traefik}"
BADGER_REPO="${BADGER_REPO:-fosrl/badger}"

# Image names as they appear in docker-compose.yml (without the tag)
PANGOLIN_IMAGE="fosrl/pangolin"
GERBIL_IMAGE="fosrl/gerbil"
TRAEFIK_IMAGE="traefik"

PIN_PANGOLIN=""; PIN_GERBIL=""; PIN_TRAEFIK=""; PIN_BADGER=""

# ----------------------------- helpers ---------------------------------------
log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

usage() { sed -n '2,/^set -Eeuo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0; }

confirm() {
  $ASSUME_YES && return 0
  local reply
  read -r -p "$1 [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]]
}

strip_v() { printf '%s' "${1#v}"; }
major_of() { strip_v "$1" | cut -d. -f1; }

# a is newer than b ?
is_newer() {
  [[ "$1" != "$2" ]] && [[ "$(printf '%s\n%s\n' "$(strip_v "$1")" "$(strip_v "$2")" | sort -V | tail -n1)" == "$(strip_v "$1")" ]]
}

# ----------------------------- args ------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--dir)        STACK_DIR="${2:?}"; shift 2 ;;
    -y|--yes)        ASSUME_YES=true; shift ;;
    --dry-run)       DRY_RUN=true; shift ;;
    --allow-major)   ALLOW_MAJOR=true; shift ;;
    --pangolin)      PIN_PANGOLIN="${2:?}"; shift 2 ;;
    --gerbil)        PIN_GERBIL="${2:?}"; shift 2 ;;
    --traefik)       PIN_TRAEFIK="${2:?}"; shift 2 ;;
    --badger)        PIN_BADGER="${2:?}"; shift 2 ;;
    --no-rollback)   AUTO_ROLLBACK=false; shift ;;
    --keep)          KEEP_BACKUPS="${2:?}"; shift 2 ;;
    --timeout)       HEALTH_TIMEOUT="${2:?}"; shift 2 ;;
    --url)           DASHBOARD_URL="${2:?}"; shift 2 ;;
    -h|--help)       usage ;;
    *) die "Unknown option: $1 (see --help)" ;;
  esac
done

# ----------------------------- preflight -------------------------------------
cd "$STACK_DIR" || die "Cannot cd to $STACK_DIR"
COMPOSE_FILE=""
for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
  [[ -f "$f" ]] && { COMPOSE_FILE="$f"; break; }
done
[[ -n "$COMPOSE_FILE" ]] || die "No compose file found in $STACK_DIR"
[[ -d config ]] || die "No ./config directory in $STACK_DIR"

TRAEFIK_CFG="config/traefik/traefik_config.yml"

command -v docker >/dev/null || die "docker not found"
command -v curl   >/dev/null || die "curl not found"

# Use sudo for docker only if needed
if docker info >/dev/null 2>&1; then
  DOCKER="docker"
elif sudo -n docker info >/dev/null 2>&1 || { [[ -t 0 ]] && sudo docker info >/dev/null 2>&1; }; then
  DOCKER="sudo docker"
else
  die "Cannot talk to Docker (try running as root or adding your user to the docker group)"
fi
DC="$DOCKER compose"
$DC version >/dev/null 2>&1 || die "'docker compose' plugin not available"

# Prevent concurrent runs
LOCKFILE="/tmp/pangolin-update-$(printf '%s' "$PWD" | md5sum | cut -c1-8).lock"
exec 9>"$LOCKFILE"
flock -n 9 || die "Another update is already running (lock: $LOCKFILE)"

# ----------------------------- version lookup --------------------------------
github_latest() {
  local repo="$1" auth=() out tag
  [[ -n "${GITHUB_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  out="$(curl -fsSL "${auth[@]}" -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$repo/releases/latest")" \
        || die "Could not query GitHub for $repo (rate limited or offline?)"
  tag="$(printf '%s' "$out" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  [[ -n "$tag" ]] || die "No stable release tag found for $repo"
  printf '%s' "$tag"
}

# Read current tag of an image from the compose file (prints empty if absent)
current_image_tag() {
  local image="$1"
  grep -E "^[[:space:]]*image:" "$COMPOSE_FILE" \
    | sed -E "s/^[[:space:]]*image:[[:space:]]*[\"']?//; s/[\"']?[[:space:]]*(#.*)?$//" \
    | grep -E "(^|/)${image//\//\\/}:" | head -n1 | sed -E 's/^.*://'
}

has_image() { grep -E "^[[:space:]]*image:" "$COMPOSE_FILE" | grep -qE "(^|/)${1//\//\\/}:"; }

current_badger_version() {
  [[ -f "$TRAEFIK_CFG" ]] || return 0
  awk '/moduleName:.*fosrl\/badger/ {f=1; next} f && /version:/ {gsub(/.*version:[[:space:]]*["'\'']?|["'\'']?[[:space:]]*$/, ""); print; exit}' "$TRAEFIK_CFG"
}

# Replace the tag on an image line, preserving the file's style
set_image_tag() {
  local image="$1" tag="$2" file="$3"
  sed -E -i "s#^([[:space:]]*image:[[:space:]]*[\"']?([^[:space:]\"']*/)?${image//\//\\/}):[^[:space:]\"']+#\1:${tag}#" "$file"
}

set_badger_version() {
  local ver="$1" file="$2" tmp
  tmp="$(mktemp)"
  awk -v v="$ver" '
    /moduleName:.*fosrl\/badger/ {f=1}
    f && /version:/ { sub(/version:.*/, "version: \"" v "\""); f=0 }
    {print}
  ' "$file" > "$tmp"
  cat "$tmp" > "$file"; rm -f "$tmp"
}

# Style-preserving target tag: keep "v" prefix convention of the current tag
match_style() {  # match_style CURRENT LATEST
  local cur="$1" new="$2"
  if [[ "$cur" == v* ]]; then printf 'v%s' "$(strip_v "$new")"; else printf '%s' "$(strip_v "$new")"; fi
}

# ----------------------------- current state ---------------------------------
log "Stack directory: $PWD  (compose file: $COMPOSE_FILE)"
log "Currently running images:"
$DC images || true

CUR_PANGOLIN="$(current_image_tag "$PANGOLIN_IMAGE" || true)"
CUR_GERBIL="$(current_image_tag "$GERBIL_IMAGE" || true)"
CUR_TRAEFIK="$(current_image_tag "$TRAEFIK_IMAGE" || true)"
CUR_BADGER="$(current_badger_version || true)"

# ----------------------------- target versions -------------------------------
log "Looking up latest stable releases..."
resolve() {  # resolve PIN REPO
  if [[ -n "$1" ]]; then printf '%s' "$1"; else github_latest "$2"; fi
}
LATEST_PANGOLIN="$(resolve "$PIN_PANGOLIN" "$PANGOLIN_REPO")"
LATEST_GERBIL="$(resolve "$PIN_GERBIL" "$GERBIL_REPO")"
LATEST_TRAEFIK="$(resolve "$PIN_TRAEFIK" "$TRAEFIK_REPO")"
LATEST_BADGER="$(resolve "$PIN_BADGER" "$BADGER_REPO")"

# component | present? | current | target
declare -A TARGET CURRENT PRESENT
plan_component() {  # name present current latest
  local name="$1" present="$2" cur="$3" latest="$4" tgt
  PRESENT[$name]="$present"; CURRENT[$name]="$cur"
  if [[ "$present" != true ]]; then TARGET[$name]=""; return; fi
  tgt="$(match_style "${cur:-$latest}" "$latest")"
  # Never downgrade unless explicitly pinned
  if [[ -n "$cur" && "$cur" != latest ]] \
     && [[ "$(strip_v "$tgt")" != "$(strip_v "$cur")" ]] \
     && ! is_newer "$tgt" "$cur"; then
    case "$name" in pangolin) [[ -n "$PIN_PANGOLIN" ]] || tgt="$cur";;
                    gerbil)   [[ -n "$PIN_GERBIL"   ]] || tgt="$cur";;
                    traefik)  [[ -n "$PIN_TRAEFIK"  ]] || tgt="$cur";;
                    badger)   [[ -n "$PIN_BADGER"   ]] || tgt="$cur";; esac
  fi
  TARGET[$name]="$tgt"
}

has_image "$PANGOLIN_IMAGE" && p=true || p=false; plan_component pangolin "$p" "$CUR_PANGOLIN" "$LATEST_PANGOLIN"
has_image "$GERBIL_IMAGE"   && p=true || p=false; plan_component gerbil   "$p" "$CUR_GERBIL"   "$LATEST_GERBIL"
has_image "$TRAEFIK_IMAGE"  && p=true || p=false; plan_component traefik  "$p" "$CUR_TRAEFIK"  "$LATEST_TRAEFIK"
[[ -n "$CUR_BADGER" ]] && p=true || p=false;       plan_component badger   "$p" "$CUR_BADGER"   "$LATEST_BADGER"

echo
printf '%-10s %-16s %-16s\n' "Component" "Current" "Target"
printf '%-10s %-16s %-16s\n' "---------" "-------" "------"
CHANGES=0
for c in pangolin gerbil traefik badger; do
  if [[ "${PRESENT[$c]}" == true ]]; then
    printf '%-10s %-16s %-16s\n' "$c" "${CURRENT[$c]:-?}" "${TARGET[$c]}"
    [[ "$(strip_v "${CURRENT[$c]:-}")" != "$(strip_v "${TARGET[$c]}")" ]] && CHANGES=$((CHANGES+1))
  else
    printf '%-10s %-16s %-16s\n' "$c" "(not found)" "-"
  fi
done
echo

# Major-version guard (incremental upgrades preferred)
if ! $ALLOW_MAJOR; then
  for c in pangolin gerbil traefik badger; do
    [[ "${PRESENT[$c]}" == true && -n "${CURRENT[$c]:-}" && "${CURRENT[$c]}" != latest ]] || continue
    if [[ "$(major_of "${CURRENT[$c]}")" != "$(major_of "${TARGET[$c]}")" ]]; then
      die "$c would jump major version (${CURRENT[$c]} -> ${TARGET[$c]}). Read the release notes, step through releases with --$c VERSION, or pass --allow-major."
    fi
  done
fi

if [[ $CHANGES -eq 0 ]]; then
  log "Everything is already up to date. Nothing to do."
  exit 0
fi

if $DRY_RUN; then
  log "Dry run: no changes made."
  exit 0
fi

confirm "Proceed with the update (this will stop the stack briefly)?" || { log "Aborted."; exit 0; }

# ----------------------------- backup ----------------------------------------
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="config-backup-$STAMP"
COMPOSE_BAK="${COMPOSE_FILE}.bak-$STAMP"

log "Backing up config -> $BACKUP_DIR"
$DOCKER >/dev/null 2>&1 || true
if [[ -r config && -w . ]]; then
  cp -a config "$BACKUP_DIR" 2>/dev/null || sudo cp -a config "$BACKUP_DIR"
else
  sudo cp -a config "$BACKUP_DIR"
fi
cp -a "$COMPOSE_FILE" "$COMPOSE_BAK"

# Optional PostgreSQL dump
PG_SERVICE="$($DC config --services 2>/dev/null | grep -Ei '^(postgres|postgresql|pgsql|db)$' | head -n1 || true)"
if [[ -n "$PG_SERVICE" ]] && [[ -n "$($DC ps -q "$PG_SERVICE" 2>/dev/null)" ]]; then
  log "PostgreSQL service '$PG_SERVICE' detected - dumping database"
  if $DC exec -T "$PG_SERVICE" sh -c 'pg_dumpall -U "${POSTGRES_USER:-postgres}"' > "pg-backup-$STAMP.sql" 2>/dev/null; then
    log "PostgreSQL dump saved to pg-backup-$STAMP.sql"
  else
    rm -f "pg-backup-$STAMP.sql"
    warn "pg_dumpall failed. Back up PostgreSQL manually before continuing."
    confirm "Continue anyway?" || die "Aborted: PostgreSQL backup failed."
  fi
fi

# ----------------------------- rollback --------------------------------------
rollback() {
  warn "Rolling back to the previous compose file and config backup..."
  $DC down || true
  cp -a "$COMPOSE_BAK" "$COMPOSE_FILE"
  sudo rm -rf config 2>/dev/null || rm -rf config
  cp -a "$BACKUP_DIR" config 2>/dev/null || sudo cp -a "$BACKUP_DIR" config
  $DC up -d || true
  warn "Rollback finished. If you use PostgreSQL, restore pg-backup-$STAMP.sql manually if the schema was migrated."
}

fail() {
  warn "$1"
  $DC logs --tail=60 2>&1 || true
  if $AUTO_ROLLBACK && { $ASSUME_YES || confirm "Roll back now?"; }; then
    rollback
  else
    warn "Not rolling back. Backups: $BACKUP_DIR, $COMPOSE_BAK"
  fi
  exit 1
}

# ----------------------------- apply -----------------------------------------
log "Stopping stack..."
$DC down

log "Updating tags..."
[[ "${PRESENT[pangolin]}" == true ]] && set_image_tag "$PANGOLIN_IMAGE" "${TARGET[pangolin]}" "$COMPOSE_FILE"
[[ "${PRESENT[gerbil]}"   == true ]] && set_image_tag "$GERBIL_IMAGE"   "${TARGET[gerbil]}"   "$COMPOSE_FILE"
[[ "${PRESENT[traefik]}"  == true ]] && set_image_tag "$TRAEFIK_IMAGE"  "${TARGET[traefik]}"  "$COMPOSE_FILE"
if [[ "${PRESENT[badger]}" == true ]]; then
  if [[ -w "$TRAEFIK_CFG" ]]; then
    set_badger_version "${TARGET[badger]}" "$TRAEFIK_CFG"
  else
    sudo bash -c "$(declare -f set_badger_version); set_badger_version '${TARGET[badger]}' '$TRAEFIK_CFG'"
  fi
fi

$DC config -q || fail "Updated compose file is invalid."

log "Pulling images..."
$DC pull || fail "docker compose pull failed."

log "Starting stack..."
$DC up -d || fail "docker compose up failed."

# ----------------------------- verify ----------------------------------------
log "Waiting up to ${HEALTH_TIMEOUT}s for containers to become healthy..."
deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
healthy=false
while (( $(date +%s) < deadline )); do
  ids="$($DC ps -q)"
  if [[ -n "$ids" ]]; then
    bad=0
    for id in $ids; do
      state="$($DOCKER inspect -f '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id")"
      status="${state%%|*}"; health="${state##*|}"
      if [[ "$status" != "running" || "$health" == "starting" || "$health" == "unhealthy" ]]; then bad=1; fi
    done
    if (( bad == 0 )); then healthy=true; break; fi
  fi
  sleep 5
done
$healthy || fail "Containers did not become healthy within ${HEALTH_TIMEOUT}s."

# Give Pangolin a moment, then check for migration errors in the logs
sleep 5
if $DC logs --tail=200 2>&1 | grep -Eiq 'migration.*(fail|error)|failed to (run|apply) migration'; then
  fail "Migration errors detected in logs."
fi

if [[ -n "$DASHBOARD_URL" ]]; then
  curl -fsSk -o /dev/null --max-time 15 "$DASHBOARD_URL" \
    || fail "Dashboard probe failed: $DASHBOARD_URL"
  log "Dashboard responded: $DASHBOARD_URL"
fi

log "Update succeeded."
$DC images

# ----------------------------- cleanup ---------------------------------------
log "Pruning old backups (keeping newest $KEEP_BACKUPS)..."
for pattern in 'config-backup-*' "${COMPOSE_FILE}.bak-*" 'pg-backup-*.sql'; do
  # shellcheck disable=SC2012
  ls -1dt $pattern 2>/dev/null | tail -n +"$((KEEP_BACKUPS+1))" | while read -r old; do
    rm -rf -- "$old" 2>/dev/null || sudo rm -rf -- "$old"
  done
done

cat <<EOF

Next, verify manually:
  - Open the dashboard
  - Test one public resource
  - Test one private resource / site connection
  - Test any relay-dependent tunnel
Backups kept in: $PWD ($BACKUP_DIR, $COMPOSE_BAK)
EOF





: '
#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
require_root; load_config; require_tools; ensure_install

assume_yes=false
[[ "${1:-}" == --yes ]] && assume_yes=true
[[ $# -le 1 ]] || die "Usage: $0 [--yes]"
compose_file="$(find_compose_file)"
log "Pangolin update will use image tags currently recorded in $compose_file. This script does not rewrite tags or force latest."
if [[ "$assume_yes" != true ]] && ! confirm "Back up, stop, pull configured images, and restart Pangolin?"; then die "Update cancelled"; fi

backup_script="$SCRIPT_DIR/backup.sh"
UPDATE_BACKUP="${UPDATE_BACKUP:-true}"
if [[ "$UPDATE_BACKUP" == true ]]; then
  "$backup_script"
else
  warn "UPDATE_BACKUP=false: proceeding without an automated backup"
fi

cd "$INSTALL_DIR"
log "Validating Compose configuration"
compose_cmd -f "$compose_file" config --quiet
log "Pulling image versions specified by the current Compose configuration"
compose_cmd -f "$compose_file" pull
log "Starting Pangolin services"
compose_cmd -f "$compose_file" up -d --remove-orphans
sleep 5
compose_cmd -f "$compose_file" ps

if compose_cmd -f "$compose_file" ps --status running -q 2>/dev/null | grep -q .; then
  log "At least one container is running. Review health and application logs before considering update complete."
else
  warn "No running containers detected. Recent logs follow:"
  compose_cmd -f "$compose_file" logs --tail 100 || true
  die "Update verification failed. Restore from the pre-update backup if necessary."
fi
log "Update command completed. Verify dashboard, resources, and tunnels manually."
'
