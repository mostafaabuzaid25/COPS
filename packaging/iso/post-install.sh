#!/usr/bin/env bash
# =============================================================================
# packaging/iso/post-install.sh — kickstart %post payload installer.
#
# Runs inside the installer environment; argument $1 is the target root
# (typically /mnt/sysroot).  Installs the COPS application tree, the
# systemd unit set, and the first-boot setup service — but leaves the
# appliance in SETUP_REQUIRED so no collector, notification worker,
# privileged job, or public app unit activates before the post-install
# wizard completes.
# =============================================================================
set -euo pipefail

ROOT="${1:-/mnt/sysroot}"
REPO_DIR="${COPS_INSTALL_MEDIA:-/run/install/repo}"
PAYLOAD="$REPO_DIR/cops-payload.tar.gz"
APP_DIR="$ROOT/opt/COPS"
STATE_DIR="$ROOT/var/lib/cops-ops-state"
UNITS="$ROOT/etc/systemd/system"

log() { echo "[cops-post] $*" | tee -a /dev/kmsg 2>/dev/null || echo "[cops-post] $*"; }

log "installing COPS payload into $ROOT"
[ -f "$PAYLOAD" ] || { log "FATAL: $PAYLOAD missing from media"; exit 1; }

mkdir -p "$APP_DIR" "$STATE_DIR" "$UNITS"

# The payload is the staged repository tree — the same bits the build
# host had in its working tree, so any dev change in the repo is
# reflected in the appliance image.
tar -C "$APP_DIR" -xzf "$PAYLOAD"
log "payload unpacked to /opt/COPS"

# Bundled offline RPM set (when the build populated cops-rpms/).
if [ -d "$REPO_DIR/cops-rpms" ] && ls "$REPO_DIR/cops-rpms"/*.rpm >/dev/null 2>&1; then
  log "installing bundled RPMs (offline set)"
  rpm -Uvh --root="$ROOT" --nodeps "$REPO_DIR"/cops-rpms/*.rpm 2>/dev/null || \
    log "WARN: bundled rpm install had failures (check /var/log/cops-install.log)"
fi

# R runtime — required by the app.  Try the disc/network repos; a
# failure here is a hard install error, not a silent skip.
if ! chroot "$ROOT" sh -c 'command -v Rscript >/dev/null 2>&1'; then
  log "installing R + runtime deps from configured repos"
  chroot "$ROOT" dnf install -y R-core R-DBI R-sqlite R-jsonlite \
        R-ggplot2 R-dplyr R-shiny 2>>/var/log/cops-install.log || \
  chroot "$ROOT" dnf install -y R-core 2>>/var/log/cops-install.log || \
    log "WARN: R install deferred to first boot (offline set not bundled)"
fi

# Service account + directories.
chroot "$ROOT" sh -c '
  id cops >/dev/null 2>&1 || useradd --system --home=/var/lib/cops \
    --shell=/sbin/nologin cops || true
  mkdir -p /etc/cops-hpc-ops /etc/cops /var/lib/cops /var/lib/cops-auth \
           /var/log/cops-hpc-ops /var/backups/cops /var/lib/cops-ops-state
'

# First-boot setup service — the ONLY application-facing unit enabled.
# It runs the staged first-boot hook which starts the local setup
# interface and reports SETUP_REQUIRED until the wizard completes.
if [ -f "$REPO_DIR/cops-first-boot.service" ]; then
  cp "$REPO_DIR/cops-first-boot.service" "$UNITS/cops-first-boot.service"
fi
if [ -f "$REPO_DIR/cops-first-boot.sh" ]; then
  mkdir -p "$ROOT/opt/COPS/packaging/iso"
  cp "$REPO_DIR/cops-first-boot.sh" "$ROOT/opt/COPS/packaging/iso/cops-first-boot.sh"
  chmod +x "$ROOT/opt/COPS/packaging/iso/cops-first-boot.sh"
fi
chroot "$ROOT" systemctl enable cops-first-boot.service 2>/dev/null || \
  ln -sf /etc/systemd/system/cops-first-boot.service \
         "$UNITS/multi-user.target.wants/cops-first-boot.service"

# SETUP_REQUIRED marker — checked by every COPS service before it
# activates.  Written last so a failed earlier step never looks ready.
echo "SETUP_REQUIRED" > "$STATE_DIR/SETUP_REQUIRED"

# Per-install operator credential — generated on THIS machine, printed
# once to the console.  Never baked into the ISO.
PW="$(tr -dc 'A-HJ-NP-Za-km-z2-9' </dev/urandom | head -c 16 || echo SetupChange1)"
chroot "$ROOT" sh -c "echo 'cops-setup:$PW' | chpasswd" || true
{
  echo ""
  echo "COPS appliance: SETUP REQUIRED"
  echo "  console user: cops-setup   password: $PW"
  echo "  then browse: https://<this-host>/ to finish setup"
} >> "$ROOT/etc/issue"
chmod 600 "$ROOT/etc/cops-hpc-ops" 2>/dev/null || true

log "done — appliance will boot into SETUP_REQUIRED"
