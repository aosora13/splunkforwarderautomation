#!/usr/bin/env bash
# Idempotent Splunk UF install / upgrade / remove for RHEL-family (rpm) and Debian-family (deb).
# Runs as root from the VM Application download folder (bundle extracted to ./pkg).
#
# Bundle layout (built by Publish-SplunkUF.ps1):
#   pkg/install.sh
#   pkg/splunkforwarder-<ver>-<build>.x86_64.rpm   (optional)
#   pkg/splunkforwarder-<ver>-<build>-linux-amd64.deb (optional)
#   pkg/VERSION      -> e.g. 9.3.1
#   pkg/config.env   -> DEPLOYMENT_SERVER=ds.contoso.gov:8089
#
# Exit codes: 0 ok, 1 error, 2 refused downgrade.
set -euo pipefail

ACTION="${1:-install}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPLUNK_HOME=/opt/splunkforwarder
SPLUNK_USER=splunkfwd
SPLUNK_BIN="$SPLUNK_HOME/bin/splunk"
UNIT=SplunkForwarder
LOG_DIR=/var/log/splunkuf-vmapp
DC_APP="$SPLUNK_HOME/etc/apps/org_deploymentclient/local"

mkdir -p "$LOG_DIR"
exec > >(tee -a "$LOG_DIR/${ACTION}-$(date +%Y%m%d-%H%M%S).log") 2>&1

log() { echo "[$(date -u +%FT%TZ)] $*"; }

# ---- package manager -------------------------------------------------------
if command -v rpm >/dev/null 2>&1 && { command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; }; then
  PKGTYPE=rpm
elif command -v dpkg >/dev/null 2>&1; then
  PKGTYPE=deb
else
  log "ERROR: no supported package manager (rpm/dpkg)"; exit 1
fi

installed_version() {
  local v=""
  if [[ $PKGTYPE == rpm ]]; then
    v="$(rpm -q --qf '%{VERSION}' splunkforwarder 2>/dev/null || true)"
    [[ $v == *"not installed"* ]] && v=""
  else
    v="$(dpkg-query -W -f='${Version}' splunkforwarder 2>/dev/null || true)"
  fi
  echo "${v%%[-+]*}"
}

unit_exists() { systemctl list-unit-files "${UNIT}.service" --no-legend 2>/dev/null | grep -q "${UNIT}"; }

stop_uf() {
  if unit_exists; then
    systemctl stop "$UNIT" || true
  elif [[ -x $SPLUNK_BIN ]]; then
    runuser -u "$SPLUNK_USER" -- "$SPLUNK_BIN" stop || "$SPLUNK_BIN" stop || true
  fi
}

disable_bootstart() {
  if unit_exists && [[ -x $SPLUNK_BIN ]]; then
    "$SPLUNK_BIN" disable boot-start || true
  fi
}

ensure_user() {
  if ! id "$SPLUNK_USER" >/dev/null 2>&1; then
    log "Creating service user $SPLUNK_USER"
    useradd --system --no-create-home --home-dir "$SPLUNK_HOME" --shell /sbin/nologin "$SPLUNK_USER"
  fi
}

seed_first_run() {
  # Admin account: random password, consumed and deleted by splunkd on first start.
  if [[ ! -f $SPLUNK_HOME/etc/passwd ]]; then
    log "Seeding admin user (random password)"
    local pw
    pw="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
    install -d -m 0700 "$SPLUNK_HOME/etc/system/local"
    umask 077
    printf '[user_info]\nUSERNAME = admin\nPASSWORD = %s\n' "$pw" > "$SPLUNK_HOME/etc/system/local/user-seed.conf"
  fi
  # Deployment client: only written if not already managed.
  local ds=""
  [[ -f $HERE/config.env ]] && ds="$(sed -n 's/^DEPLOYMENT_SERVER=//p' "$HERE/config.env" | tr -d '\r')"
  if [[ -n $ds && ! -f $DC_APP/deploymentclient.conf ]]; then
    log "Writing deployment client -> $ds"
    install -d "$DC_APP"
    printf '[deployment-client]\n\n[target-broker:deploymentServer]\ntargetUri = %s\n' "$ds" > "$DC_APP/deploymentclient.conf"
  fi
}

start_uf() {
  chown -R "$SPLUNK_USER:$SPLUNK_USER" "$SPLUNK_HOME"
  # First start as the service user accepts license and runs any upgrade migration non-interactively.
  runuser -u "$SPLUNK_USER" -- "$SPLUNK_BIN" start --accept-license --answer-yes --no-prompt
  runuser -u "$SPLUNK_USER" -- "$SPLUNK_BIN" stop
  "$SPLUNK_BIN" enable boot-start -user "$SPLUNK_USER" -systemd-managed 1 --accept-license --answer-yes --no-prompt
  systemctl daemon-reload
  systemctl enable "$UNIT"
  systemctl start "$UNIT"
  systemctl is-active --quiet "$UNIT" && log "$UNIT is active"
}

install_pkg() {
  local f
  if [[ $PKGTYPE == rpm ]]; then
    f="$(ls "$HERE"/*.rpm 2>/dev/null | head -n1 || true)"
    [[ -z $f ]] && { log "ERROR: no .rpm in bundle"; exit 1; }
    rpm -Uvh --replacepkgs "$f"
  else
    f="$(ls "$HERE"/*.deb 2>/dev/null | head -n1 || true)"
    [[ -z $f ]] && { log "ERROR: no .deb in bundle"; exit 1; }
    dpkg -i "$f"
  fi
}

# ---- actions ---------------------------------------------------------------
CURRENT="$(installed_version)"

if [[ $ACTION == remove ]]; then
  if [[ -z $CURRENT ]]; then log "UF not installed; nothing to remove."; exit 0; fi
  stop_uf; disable_bootstart
  if [[ $PKGTYPE == rpm ]]; then rpm -e splunkforwarder; else dpkg -P splunkforwarder; fi
  rm -rf "$SPLUNK_HOME"
  log "UF removed."
  exit 0
fi

TARGET="$(tr -d '[:space:]' < "$HERE/VERSION")"
log "Package type: $PKGTYPE  Installed: ${CURRENT:-none}  Target: $TARGET"

if [[ -n $CURRENT ]]; then
  if [[ $CURRENT == "$TARGET" ]]; then
    log "Already at target version."
    unit_exists && { systemctl is-active --quiet "$UNIT" || systemctl start "$UNIT"; }
    exit 0
  fi
  newest="$(printf '%s\n%s\n' "$CURRENT" "$TARGET" | sort -V | tail -n1)"
  if [[ $newest == "$CURRENT" ]]; then log "ERROR: refusing downgrade $CURRENT -> $TARGET"; exit 2; fi
  log "Upgrading $CURRENT -> $TARGET"
  stop_uf; disable_bootstart
else
  log "Fresh install of $TARGET"
fi

install_pkg
ensure_user
seed_first_run
start_uf
log "UF now at $(installed_version)"
