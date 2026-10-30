#!/usr/bin/env bash
# =============================================================================
# packaging/iso/post-install.sh — kickstart %post payload installer.
#
# Runs from the kickstart `%post --nochroot` section — inside the INSTALLER
# environment, never chrooted — so /run/install/repo (the install media) is
# reachable.  Argument $1 is the target root (typically /mnt/sysroot).
# Everything that touches the target goes through $ROOT or `chroot $ROOT`.
#
# Installs the COPS application tree, the systemd unit set, and the
# first-boot setup service — but leaves the appliance in SETUP_REQUIRED so
# no collector, notification worker, privileged job, or public app unit
# activates before the post-install wizard completes.
#
# Failure policy: required steps are FATAL.  The bundled RPM set
# (cops-rpms/, populated only by an explicit build step) must be a complete
# dependency closure — a partial offline install is never silently shipped.
# =============================================================================
set -euo pipefail

ROOT="${1:-/mnt/sysroot}"
REPO_DIR="${COPS_INSTALL_MEDIA:-/run/install/repo}"
PAYLOAD="$REPO_DIR/cops-payload.tar.gz"
APP_DIR="$ROOT/opt/COPS"
STATE_DIR="$ROOT/var/lib/cops-ops-state"
UNITS="$ROOT/etc/systemd/system"

log()  { echo "[cops-post] $*" | tee -a /dev/kmsg 2>/dev/null || echo "[cops-post] $*"; }
die()  { log "FATAL: $*"; exit 1; }

log "installing COPS payload into $ROOT"
[ -f "$PAYLOAD" ] || die "$PAYLOAD missing from media"

mkdir -p "$APP_DIR" "$STATE_DIR" "$UNITS"

# The payload is the staged repository tree — the same bits the build
# host had in its working tree, so any dev change in the repo is
# reflected in the appliance image.
tar -C "$APP_DIR" -xzf "$PAYLOAD" || die "payload untar failed"
log "payload unpacked to /opt/COPS"

# Bundled offline RPM set (only when the build populated cops-rpms/).
# The set must be a COMPLETE dependency closure — --nodeps is never used,
# so a broken bundle fails the install loudly instead of shipping a
# half-installed runtime.
if [ -d "$REPO_DIR/cops-rpms" ] && ls "$REPO_DIR/cops-rpms"/*.rpm >/dev/null 2>&1; then
  log "installing bundled RPMs (offline set — full dependency closure required)"
  rpm -Uvh --root="$ROOT" "$REPO_DIR"/cops-rpms/*.rpm \
    || die "bundled rpm install failed — incomplete dependency closure (see /var/log/cops-install.log)"
fi

# R runtime — required by the app and the setup wizard.  Bundled rpms may
# already have provided it; otherwise try the configured repos.  No
# Rscript at the end of this step is a hard install error — the appliance
# would be unable to serve the setup wizard otherwise.
if ! chroot "$ROOT" sh -c 'command -v Rscript >/dev/null 2>&1'; then
  log "installing R + runtime deps from configured repos"
  mkdir -p "$ROOT/var/log"
  chroot "$ROOT" dnf install -y R-core R-DBI R-sqlite R-jsonlite \
        R-ggplot2 R-dplyr R-shiny 2>>"$ROOT/var/log/cops-install.log" || \
  chroot "$ROOT" dnf install -y R-core 2>>"$ROOT/var/log/cops-install.log" || \
    die "R runtime install failed — provide network repos or a complete cops-rpms bundle"
  chroot "$ROOT" sh -c 'command -v Rscript >/dev/null 2>&1' || \
    die "Rscript still missing after R install — appliance cannot serve setup"
fi

# Service account + directories.  useradd failure is fatal — a missing
# service account is a broken install, not a warning.
chroot "$ROOT" sh -c '
  set -e
  id cops >/dev/null 2>&1 || useradd --system --home=/var/lib/cops \
    --shell=/sbin/nologin cops
  mkdir -p /etc/cops-hpc-ops /etc/cops /var/lib/cops /var/lib/cops-auth \
           /var/log/cops-hpc-ops /var/backups/cops /var/lib/cops-ops-state
' || die "service account / base directory setup failed"

# First-boot setup units — the ONLY application-facing units enabled.
# cops-first-boot serves the loopback Shiny setup wizard;
# cops-setup-tls terminates HTTPS on the appliance address and proxies to
# it.  Both are gated on SETUP_REQUIRED and retire automatically when the
# wizard-driven activation removes the marker.
for unit in cops-first-boot.service cops-setup-tls.service; do
  if [ -f "$REPO_DIR/$unit" ]; then
    cp "$REPO_DIR/$unit" "$UNITS/$unit" || die "unit install failed: $unit"
    mkdir -p "$UNITS/multi-user.target.wants"
    ln -sf "/etc/systemd/system/$unit" \
           "$UNITS/multi-user.target.wants/$unit" \
      || die "unit enable failed: $unit"
    log "enabled $unit (gated on SETUP_REQUIRED)"
  else
    die "$unit missing from media — build payload incomplete"
  fi
done
# The first-boot hook ships inside the payload (packaging/iso/) — the copy
# below is belt-and-suspenders for media that carried it separately.
if [ -f "$REPO_DIR/cops-first-boot.sh" ]; then
  mkdir -p "$ROOT/opt/COPS/packaging/iso"
  cp "$REPO_DIR/cops-first-boot.sh" "$ROOT/opt/COPS/packaging/iso/cops-first-boot.sh"
  chmod +x "$ROOT/opt/COPS/packaging/iso/cops-first-boot.sh"
fi
chroot "$ROOT" systemctl enable cops-first-boot.service \
                                      cops-setup-tls.service 2>/dev/null || true

# SETUP_REQUIRED marker — checked by every COPS service before it
# activates.  Written before the credential step so a failure below can
# never leave the appliance looking configured.
echo "SETUP_REQUIRED" > "$STATE_DIR/SETUP_REQUIRED"

# Per-install operator credential — generated on THIS machine.
#   * printed once to the installer console (transient %post output);
#   * handed to first boot through a 0600 root-only transient file that
#     cops-first-boot.sh reads, prints ONCE to /dev/console, and DELETES —
#     so the password never persists in the image, the journal, or
#     /etc/issue;
#   * a failure to set the password is FATAL: an appliance without its
#     console credential is an unusable install, not a degraded one.
PW="$(tr -dc 'A-HJ-NP-Za-km-z2-9' </dev/urandom | head -c 16)"
[ -n "$PW" ] || die "could not generate cops-setup password"
printf 'cops-setup:%s\n' "$PW" | chroot "$ROOT" /usr/sbin/chpasswd \
  || die "setting cops-setup password failed"
umask 077
printf 'cops-setup\n%s\n' "$PW" > "$STATE_DIR/.setup-console-credentials" \
  || die "could not stage one-time console credential"
chmod 0600 "$STATE_DIR/.setup-console-credentials"

# Printed to /dev/console — never to stdout, so --log=%post logging cannot
# persist it.  No stdout fallback: if the console is unreachable the
# credential still reaches the operator once via the first-boot console
# print (staged file above); it must never land in a log file.
{
  echo ""
  echo "=================================================================="
  echo " COPS appliance — console credential (shown once, transient):"
  echo "   user: cops-setup    password: $PW"
  echo " The same credential is printed ONCE to the system console at"
  echo " first boot and then deleted.  It is never written to a log or"
  echo " /etc/issue."
  echo "=================================================================="
} > /dev/console 2>/dev/null || \
  log "console unavailable — cops-setup credential will print at first boot"
unset PW

# /etc/issue carries the setup URL only — never credentials.
{
  echo ""
  echo "COPS appliance: SETUP REQUIRED"
  echo "  Browse to https://<this-host>/ to finish setup."
  echo "  Console credentials are printed once on this console at first boot."
} >> "$ROOT/etc/issue"
chmod 0700 "$ROOT/etc/cops-hpc-ops"

log "done — appliance will boot into SETUP_REQUIRED"
