# COPS Agent Notes

Useful commands and runtime details discovered while working on this repo.

## Verification

```bash
Rscript --vanilla -e 'res <- parse("app.R"); cat("app.R parses OK\n")'
Rscript --vanilla tests/test-collection.R   # expected: collection architecture tests: OK
Rscript --vanilla tests/test-rule-engine.R  # expected: rule engine tests: OK
Rscript --vanilla -e 'res <- parse("R/network.R"); cat("network.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/network_ui.R"); cat("network_ui.R parses OK\n")'
```

### Sanity check

```bash
./bin/cops-sanity-check
```

Exit codes:

| Exit code | Meaning |
| --- | --- |
| `0` | Overall PASS |
| `1` | Overall WARN (no FAIL) |
| `2` | Overall FAIL |

## Services

```bash
sudo systemctl restart ksl-hpc-ops-shiny ksl-hpc-ops-websockify
systemctl is-active ksl-hpc-ops-shiny ksl-hpc-ops-websockify ksl-hpc-ops-refresh ksl-hpc-ops-audit-tailer
```

## Audit log tailer

- Service: `ksl-hpc-ops-audit-tailer.service`
- Unit path: `/etc/systemd/system/ksl-hpc-ops-audit-tailer.service`
- Script: `bin/ksl-audit-tailer`
- Reads: `/var/log/ksl-hpc-ops/audit.log`
- Emits formatted lines to stdout/journal with `SyslogIdentifier=ksl-audit`

```bash
journalctl -t ksl-audit -f                        # follow audit log live
journalctl -t ksl-audit SESSION=<session_id>      # filter by session
journalctl -t ksl-audit _AUDIT_ACTION=login       # filter by action (if structured logging is enabled)
```

## Logs

```bash
journalctl -u ksl-hpc-ops-shiny -f
journalctl -u ksl-hpc-ops-refresh -f
journalctl -u ksl-hpc-ops-websockify -f
```

## Console / SHM

- `x11vnc` is invoked with `-onetile` in `R/zz_console.R` to limit MIT-SHM segment use.
- If many console sessions fail to start, check `ipcs -m` for SHM exhaustion; `kernel.shmmni` defaults to 4096.
- Console tokens live in `/etc/ksl-hpc-ops/console-tokens`.

## Git

- `config/racks.csv` is live-updated by the refresh service. Verify status before committing; do not include unintended live BMC/RACADM edits in code commits.
