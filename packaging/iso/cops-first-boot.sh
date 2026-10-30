#!/usr/bin/env bash
# =============================================================================
# packaging/iso/cops-first-boot.sh — first-boot setup hook.
#
# While /var/lib/cops-ops-state/SETUP_REQUIRED exists this hook:
#   1. runs bin/cops-first-install --skip-services to materialize the
#      directory layout, service account, CA trust and databases —
#      generating/importing secrets AFTER OS install, never at ISO build;
#   2. starts ONLY the local setup-wizard listener (the app boots in
#      setup mode — no collectors, notification workers, privileged
#      jobs, or public ingress);
#   3. stays running so the unit reflects "setup in progress".
#
# When the wizard completes it removes SETUP_REQUIRED; this unit then
# exits and stays disabled-by-condition on subsequent boots.
# =============================================================================
set -euo pipefail

STATE=/var/lib/cops-ops-state/SETUP_REQUIRED
COPS=/opt/COPS
LOG=/var/log/cops-hpc-ops/first-boot.log
mkdir -p "$(dirname "$LOG")"

log() { echo "$(date -u +%FT%TZ) $*" | tee -a "$LOG"; }

log "first-boot hook: SETUP_REQUIRED present"
cd "$COPS"

# Materialize base install (no service activation — wizard owns that).
if [ ! -f /var/lib/cops-ops-state/.first-install-done ]; then
  log "running bin/cops-first-install --skip-services"
  if "$COPS/bin/cops-first-install" --skip-services --yes >>"$LOG" 2>&1; then
    touch /var/lib/cops-ops-state/.first-install-done
    log "first-install materialization complete"
  else
    log "first-install failed — retrying on next boot"
    exit 1
  fi
fi

# Setup-wizard listener: app in setup mode only.  The Shiny setup
# surface reads SETUP_REQUIRED and serves the wizard; the flag file is
# the single source of truth for "not yet initialized".
export COPS_SETUP_MODE=1
log "starting setup interface (Shiny setup mode on :3838)"
exec /usr/bin/env Rscript -e \
  'shiny::runApp("/opt/COPS", host="0.0.0.0", port=3838L, launch.browser=FALSE)'
