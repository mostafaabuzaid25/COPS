# COPS Agent Notes

Useful commands and runtime details discovered while working on this repo.

## Verification

```bash
Rscript --vanilla -e 'res <- parse("app.R"); cat("app.R parses OK\n")'
Rscript --vanilla tests/test-collection.R   # expected: collection architecture tests: OK
Rscript --vanilla tests/test-rule-engine.R  # expected: rule engine tests: OK
Rscript --vanilla tests/test-network-tree.R  # expected: network tree tests: OK
Rscript --vanilla tests/test-network-flow.R  # expected: network flow tests: OK
Rscript --vanilla -e 'res <- parse("R/network.R"); cat("network.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/network_tree.R"); cat("network_tree.R parses OK\n")'
Rscript --vanilla -e 'res <- parse("R/network_ui.R"); cat("network_ui.R parses OK\n")'
node --check www/network-topology.js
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
sudo systemctl restart cops-hpc-ops-shiny cops-hpc-ops-websockify
systemctl is-active cops-hpc-ops-shiny cops-hpc-ops-websockify cops-hpc-ops-refresh cops-hpc-ops-audit-tailer
```

## Audit log tailer

- Service: `cops-hpc-ops-audit-tailer.service`
- Unit path: `/etc/systemd/system/cops-hpc-ops-audit-tailer.service`
- Script: `bin/cops-audit-tailer`
- Reads: `<COPS_AUDIT_LOG>`
- Emits formatted lines to stdout/journal with `SyslogIdentifier=cops-audit`

```bash
journalctl -t cops-audit -f                        # follow audit log live
journalctl -t cops-audit SESSION=<session_id>      # filter by session
journalctl -t cops-audit _AUDIT_ACTION=login       # filter by action (if structured logging is enabled)
```

## Logs

```bash
journalctl -u cops-hpc-ops-shiny -f
journalctl -u cops-hpc-ops-refresh -f
journalctl -u cops-hpc-ops-websockify -f
```

## Console / SHM

- `x11vnc` is invoked with `-onetile` in `R/zz_console.R` to limit MIT-SHM segment use.
- If many console sessions fail to start, check `ipcs -m` for SHM exhaustion; `kernel.shmmni` defaults to 4096.
- Console tokens live in `<COPS_CONSOLE_TOKEN_FILE>`.

## Git

- `config/racks.csv` is live-updated by the refresh service. Verify status before committing; do not include unintended live BMC/RACADM edits in code commits.
