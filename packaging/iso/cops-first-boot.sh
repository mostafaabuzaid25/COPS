#!/usr/bin/env bash
# =============================================================================
# packaging/iso/cops-first-boot.sh — first-boot setup hook.
#
# While /var/lib/cops-ops-state/SETUP_REQUIRED exists this hook:
#   1. prints the per-install cops-setup console credential ONCE to
#      /dev/console (transient staged file, deleted after printing — never
#      lands in the journal, a log file, or /etc/issue);
#   2. runs bin/cops-first-install --skip-services to materialize the
#      directory layout, service account, CA trust, setup-TLS leaf and
#      databases — generating/importing secrets AFTER OS install, never
#      at ISO build.  The installer is resumable: a failed boot retries
#      only the unfinished phases;
#   3. starts ONLY the loopback setup-wizard listener (127.0.0.1:3838 —
#      never 0.0.0.0; cops-setup-tls.service owns the external TLS edge).
#      The Shiny process runs as root — the same privilege level as the
#      production cops-hpc-ops-shiny unit (docs/privilege-separation.md);
#      TLS + the one-time setup token are the boundary, and the elevated
#      setup listener is a documented known-limitation, retired when the
#      setup role deactivates;
#   4. stays running so the unit reflects "setup in progress".
#
# When activation completes it removes SETUP_REQUIRED; this unit then
# exits and stays disabled-by-condition on subsequent boots.
# =============================================================================
set -euo pipefail

STATE_DIR=/var/lib/cops-ops-state
CRED_FILE="$STATE_DIR/.setup-console-credentials"
CRED_DONE="$STATE_DIR/phases/.console-credential-printed"
COPS=/opt/COPS
LOG=/var/log/cops-hpc-ops/first-boot.log
mkdir -p "$(dirname "$LOG")" "$STATE_DIR/phases"

log() { echo "$(date -u +%FT%TZ) $*" | tee -a "$LOG"; }

# Detect the management address once for the console/issue hints.
mgmt_ip() {
  ip -4 -o route get 1.1.1.1 2>/dev/null | sed -n 's/.*src \([0-9.]*\).*/\1/p' | head -1
}

log "first-boot hook: SETUP_REQUIRED present"
cd "$COPS"

# --- 1. one-time console credential ----------------------------------------
# Staged by post-install.sh (0600, root-only).  Written to /dev/console so
# it reaches the operator at the physical/remote console without entering
# journald; the staged file is deleted immediately so the password exists
# on disk for the shortest possible window.
if [ -f "$CRED_FILE" ] && [ ! -f "$CRED_DONE" ]; then
  CRED_USER="$(sed -n '1p' "$CRED_FILE")"
  CRED_PW="$(sed -n '2p' "$CRED_FILE")"
  IP="$(mgmt_ip)"
  printed=0
  # Try every plausible console device — a write to /dev/console keeps the
  # password out of journald; fallbacks cover serial-only consoles.  The
  # staged file is deleted afterwards regardless: persisting it across
  # boots is worse than losing it (recovery: rescue-mode passwd reset).
  for cons in /dev/console /dev/tty0 /dev/ttyS0; do
    [ -w "$cons" ] || continue
    {
      echo ""
      echo "=================================================================="
      echo " COPS appliance first boot — console credential (shown ONCE):"
      echo "   user: ${CRED_USER:-cops-setup}    password: $CRED_PW"
      echo "   setup URL: https://${IP:-<this-host>}/"
      echo " This credential is printed only here and only once — it is not"
      echo " stored in the journal, a log file, or /etc/issue."
      echo "=================================================================="
      echo ""
    } > "$cons" 2>/dev/null && printed=1 && break
  done
  rm -f "$CRED_FILE"
  date -u +%FT%TZ > "$CRED_DONE"
  if [ "$printed" = 1 ]; then
    log "console credential printed once to console and purged"
  else
    log "console credential purged UNPRINTED (no writable console) — reset cops-setup password from rescue mode if console access is needed"
  fi
elif [ -f "$CRED_FILE" ]; then
  # Marker says we already printed but the file survived — purge anyway.
  rm -f "$CRED_FILE"
fi

# --- 2. materialize base install -------------------------------------------
# Resumable: finished phases are marked under $STATE_DIR/phases/ and never
# re-run; existing CA/trust material is preserved.  first-install writes
# the setup token ONLY to /dev/console + an interactive tty — the sed
# filter below is belt-and-suspenders so a cst-* token can never land in
# first-boot.log even if upstream behaviour changes.
if [ ! -f "$STATE_DIR/.first-install-done" ]; then
  log "running bin/cops-first-install --skip-services (resumable)"
  if "$COPS/bin/cops-first-install" --skip-services --yes 2>&1 \
       | sed -E 's/cst-[0-9a-f]+/[REDACTED]/g' >>"$LOG"; then
    touch "$STATE_DIR/.first-install-done"
    log "first-install materialization complete"
  else
    log "first-install failed — finished phases are kept; retrying on next boot"
    exit 1
  fi
fi

# --- 3. reachable URL hint on the console issue ----------------------------
# URL only — credentials live solely in the one-time console print above.
IP="$(mgmt_ip)"
{
  echo ""
  echo "COPS appliance: SETUP REQUIRED"
  echo "  Browse to https://${IP:-<this-host>}/ to finish setup."
  echo "  Console credentials were printed once on this console at first boot."
} > /etc/issue

# --- 4. loopback setup-wizard listener --------------------------------------
# Setup mode only: the app renders the token-gated wizard while
# SETUP_REQUIRED exists.  Bound to 127.0.0.1 — the cops-setup-tls.service
# TLS terminator is the sole external path (https://<mgmt-ip>/ -> :3838).
# The wizard's backend commands (auth-setup-bootstrap et al.) live on the
# loopback API — --skip-services leaves it off, so start it here for setup
# mode; activation enables the full set permanently.
systemctl enable --now cops-hpc-ops-api.service 2>/dev/null || \
  log "WARN: cops-hpc-ops-api failed to start — wizard backend calls will fail"
export COPS_SETUP_MODE=1
log "starting setup interface (Shiny setup mode on 127.0.0.1:3838; TLS via cops-setup-tls)"
exec /usr/bin/env Rscript -e \
  'shiny::runApp("/opt/COPS", host="127.0.0.1", port=3838L, launch.browser=FALSE)'
