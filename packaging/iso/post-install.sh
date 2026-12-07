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
  # The bundle is a full dependency closure staged as a LOCAL REPO
  # (repodata/ baked into cops-rpms/).  Goals are only the manifest's
  # top-level packages — dnf pulls the deps it needs and skips every base
  # package anaconda already installed; installing all 400+ members as
  # explicit goals fights the installed set instead of complementing it.
  mkdir -p "$ROOT/var/tmp/cops-rpms"
  cp -r "$REPO_DIR"/cops-rpms/. "$ROOT/var/tmp/cops-rpms/" \
    || die "staging bundled rpms into target failed"
  # Releasever comes from the INSTALLED sysroot's os-release — never a
  # hardcoded default.  The bundle's .releasever stamp (written by
  # cops-iso-deps) must match the target exactly: a closure built for a
  # different release cannot resolve here and must fail loudly, never
  # ship as a half-broken runtime.
  TARGET_REL="${COPS_OS_RELEASE:-}"
  if [ -z "$TARGET_REL" ]; then
    TARGET_REL="$(awk -F= '$1=="VERSION_ID" \
      { gsub(/"/, "", $2); sub(/\..*/, "", $2); print $2 }' \
      "$ROOT/etc/os-release" 2>/dev/null || true)"
  fi
  [ -n "$TARGET_REL" ] || \
    die "target OS release undetermined — set COPS_OS_RELEASE"
  BUNDLE_REL="$(sed -n 's/^releasever=//p' \
    "$REPO_DIR/cops-rpms/.releasever" 2>/dev/null | head -1)"
  if [ -n "$BUNDLE_REL" ] && [ "$BUNDLE_REL" != "$TARGET_REL" ]; then
    die "cops-rpms bundle is built for el${BUNDLE_REL} but the install target is el${TARGET_REL} — rebuild with 'bin/cops-iso-deps --releasever ${TARGET_REL}'"
  fi
  dnf --installroot="$ROOT" --releasever="$TARGET_REL" install -y --allowerasing \
      --disablerepo='*' --nogpgcheck --setopt=exclude= \
      --setopt=copsrpms.module_hotfixes=true \
      --repofrompath="copsrpms,file://$ROOT/var/tmp/cops-rpms" \
      R-core freeipmi python3-websockify novnc \
      kmod-nvidia-latest-dkms nvidia-driver-cuda nvidia-modprobe nvidia-persistenced \
    || die "bundled rpm install failed — incomplete dependency closure (see /var/log/cops-install.log)"
  rm -rf "$ROOT/var/tmp/cops-rpms"
fi

# Vendored R site-library — CRAN-only packages (ipaddress, scico, processx,
# sodium, knitr, ...) have no RPM build in any repo, so cops-iso-deps
# vendors them into r-library.tar.gz; it untars onto /usr/lib64/R/library.
RLIB_TAR="$REPO_DIR/r-library.tar.gz"
if [ -f "$RLIB_TAR" ]; then
  log "installing vendored R library ($(basename "$RLIB_TAR"))"
  mkdir -p "$ROOT/usr/lib64/R"
  tar -C "$ROOT/usr/lib64/R" -xzf "$RLIB_TAR" \
    || die "r-library.tar.gz extraction failed"
fi

# --- dependency preflight ---------------------------------------------------
# Every runtime dependency is verified BEFORE the install can succeed.
# deps.txt on the media is the manifest; the embedded fallback keeps a
# hand-built media (payload + kickstart only) equally honest.
read_deps_group() {  # $1 group name -> space-separated items
  local grp="$1"
  [ -f "$REPO_DIR/deps.txt" ] || return 1
  command -v awk >/dev/null 2>&1 || return 1
  awk -v grp="$grp" '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    { sub(/#.*/, ""); gsub(/\\/, "")
      if ($1 ~ /^(dvd|rpm|rlib):$/) { g = substr($1,1,length($1)-1); $1="" }
      if (g == grp) for (i=1;i<=NF;i++) printf "%s ", $i }' \
    "$REPO_DIR/deps.txt"
}

REQ_BINS="Rscript bmc-info ipmi-sensors ipmi-sel ipmi-fru ipmi-chassis \
ipmi-dcmi ipmipower ipmiconsole websockify snmpget snmpwalk git jq tmux \
ssh sqlite3 python3 openssl curl tar gzip rsync ip systemctl useradd chpasswd"
REQ_RLIBS="$(read_deps_group rlib || true)"
REQ_RLIBS="${REQ_RLIBS:-shiny DBI RSQLite jsonlite ggplot2 dplyr data.table processx sodium openssl knitr ipaddress scico viridisLite colorspace htmltools}"

missing_bins() {
  local b miss=""
  for b in $REQ_BINS; do
    chroot "$ROOT" sh -c "command -v $b >/dev/null 2>&1" \
      || miss="$miss $b"
  done
  echo "${miss# }"
}
missing_rlibs() {
  local pkgs="$1"
  chroot "$ROOT" /usr/bin/env PKGS="$pkgs" Rscript --vanilla -e \
    'miss <- setdiff(strsplit(Sys.getenv("PKGS"), "\\s+")[[1]],
                     rownames(installed.packages()))
     cat(miss, sep=" ")' 2>/dev/null || echo "$pkgs"
}

MISS_BINS="$(missing_bins)"
MISS_RLIBS=""
if chroot "$ROOT" sh -c 'command -v Rscript >/dev/null 2>&1'; then
  MISS_RLIBS="$(missing_rlibs "$REQ_RLIBS")"
else
  MISS_RLIBS="$REQ_RLIBS"
fi

# Best-effort repo install for whatever is still missing — only reachable
# when the install target has configured network repos.  Missing bins map
# to RPM names; missing R packages map to R-<name> (EPEL only — CRAN-only
# names stay missing and the final gate reports them).
if [ -n "$MISS_BINS$MISS_RLIBS" ]; then
  log "missing after bundle: bins='$MISS_BINS' rlibs='$MISS_RLIBS' — trying configured repos"
  mkdir -p "$ROOT/var/log"
  { chroot "$ROOT" dnf install -y R-core freeipmi python3-websockify novnc \
        net-snmp-utils git jq tmux openssh-clients sqlite \
      2>>"$ROOT/var/log/cops-install.log"; } || true
  for p in $MISS_RLIBS; do
    chroot "$ROOT" dnf install -y "R-$p" 2>>"$ROOT/var/log/cops-install.log" || true
  done
  MISS_BINS="$(missing_bins)"
  if chroot "$ROOT" sh -c 'command -v Rscript >/dev/null 2>&1'; then
    MISS_RLIBS="$(missing_rlibs "$REQ_RLIBS")"
  fi
fi

# novnc is a data dir, not a binary — verify it separately.
NOVNC_MISSING=""
[ -d "$ROOT/usr/share/novnc" ] || NOVNC_MISSING="novnc(/usr/share/novnc)"

if [ -n "$MISS_BINS$MISS_RLIBS$NOVNC_MISSING" ]; then
  die "runtime dependencies missing — bundle incomplete: \
bins:'$MISS_BINS' rlibs:'$MISS_RLIBS' $NOVNC_MISSING — rebuild media with \
'cops-iso-deps --all' on a networked staging host (see deps.txt)"
fi
log "dependency preflight passed — all bins, RPMs and R packages present"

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
PW="$(head -c 64 /dev/urandom | LC_ALL=C tr -dc 'A-HJ-NP-Za-km-z2-9' | head -c 16 || true)"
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
