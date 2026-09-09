# Troubleshooting

> [← Back to README](../README.md)

Common issues and their solutions. Each section is collapsible — click to
expand.

---

## IPMI authentication failure

<details>
<summary>BMC power discovery reports "authentication failed" for some nodes</summary>

**Symptom:** IPMI state file shows nodes with `power = unknown` and
`bmc_check = bmc_unreachable`, but the BMC is on the network. The
`ipmitool` output contains "Unable to establish IPMI session" or
"authentication failed".

**Causes & solutions:**

1. **Wrong credential profile.** The credential file
   (`<COPS_BMC_CREDS_FILE>` on <COPS_MGMT>) may not contain a profile
   that matches the BMC. Add the correct username/password pair and rerun
   collection.

2. **Profile affinity lost.** If the credential file was regenerated, the
   per-node profile affinity (`node_credentials` map) may be stale. Delete
   the `node_credentials` section and let power discovery relearn the
   correct profiles.

3. **BMC user account locked.** Some BMCs lock after N failed attempts.
   Wait for the lockout period or reset the BMC user account via the
   vendor's web UI.

4. **"Unable to establish IPMI session" is also emitted for bad passwords**
   by several BMC vendors, not just network failures. Do not classify it
   as a transport issue — try a different credential profile.

**Verify:**
```bash
# On <COPS_MGMT>, test a single BMC manually
IPMI_PASSWORD=<password> ipmitool -I lanplus -H <bmc_ip> -U <user> -E chassis power status
```

</details>

---

## SSH connection refused

<details>
<summary>SSH collector reports "unreachable" or "connection refused" for powered-on nodes</summary>

**Symptom:** IPMI power = `on` but SSH status = `unreachable` or
`timeout`.

**Causes & solutions:**

1. **SSH key not deployed.** <COPS_MGMT>'s SSH key must be authorized on
   each compute node. Verify with:
   ```bash
   ssh -o BatchMode=yes -o ConnectTimeout=10 <compute_node> echo OK
   ```

2. **Firewall blocking SSH.** Check iptables/firewalld on the compute node
   and any network firewalls between <COPS_MGMT> and the compute subnet.

3. **sshd not running.** The node may be powered on but booting, or sshd
   may have crashed. Check via IPMI SOL console or the BMC web UI.

4. **Host key changed.** If the node was reimaged, its host key changed.
   This reports as `host_key_error`, not `unreachable`. Remove the old key
   from <COPS_MGMT>'s `known_hosts` or use `StrictHostKeyChecking=accept-new`.

5. **SSH banner interference.** Some clusters emit a login banner on both
   stdout and stderr. COPS parses only `#K|` sentinel lines from the probe,
   so banners should not cause false failures. If they do, check that the
   probe is reaching the node and the sentinel markers are present.

</details>

---

## Slurm head node unreachable

<details>
<summary>Clusters page shows "no cluster registered" or state = "not_configured"</summary>

**Symptom:** The Clusters workspace shows "No cluster registered" even
though clusters are configured in `clusters.json`.

**Causes & solutions:**

1. **Wrong config path.** The live config is at `COPS_CLUSTERS_CONFIG`
   (default: `<COPS_CLUSTERS_CONFIG>`). The repo's
   `config/clusters.json` is only a template. Verify:
   ```bash
   echo $COPS_CLUSTERS_CONFIG
   cat <COPS_CLUSTERS_CONFIG> | python3 -m json.tool
   ```

2. **Cannot reach the head-node exporter.** <COPS_MGMT> must reach the
   `cops-exporter` service on the cluster's `head_node` / `login_node`. Test:
   ```bash
   curl -sS http://<head_node>:3835/health
   curl -sS http://<head_node>:3835/slurm
   ```
   If `COPS_USE_HTTP_COLLECTOR=0` or `COPS_LEGACY_SSH_FALLBACK=1` is set, also
   verify passwordless SSH:
   ```bash
   ssh -o BatchMode=yes root@<head_node> sinfo -V
   ```

3. **Slurm not running on the login node.** Check that `slurmctld` is
   running and `sinfo` returns data.

4. **Cluster entry malformed.** Each cluster in the `clusters` array needs
   at minimum `name`, `public_name`, and `head_node`. Check for JSON syntax
   errors.

5. **State file says "failed".** Check
   `collection/state/slurm.json` for the error message. In the default
   HTTP path the message will describe the `curl` failure (e.g. connection
   refused); in the legacy SSH path it will say "cannot SSH to <login_node>".

</details>

---

## BMC not found

<details>
<summary>Power control fails with "BMC IP not found for &lt;node&gt;"</summary>

**Symptom:** Clicking Power ON/OFF in the node drawer returns "BMC IP not
found for cpu-legacy-01".

**Cause:** The `bmc_map.txt` file is keyed by **legacy** node names (e.g.
`cpu-legacy-01`), not Slurm names (`cpu-node-01`). Power control converts to the
legacy name with `cops_legacy_name()` before looking up the BMC IP.

**Solutions:**

1. **Missing entry in bmc_map.txt.** Add the node's legacy name and BMC IP:
   ```
   cpu-legacy-01:<node-management-IP>
   ```

2. **Name form mismatch.** Verify the legacy name is correct. The
   difference from the Slurm name is a `t` before the trailing digits:
   `cpu-node-01` (Slurm) → `cpu-legacy-01` (legacy). Do not hand-roll the regex —
   use `cops_legacy_name()`.

3. **bmc_map_file path wrong.** Check `clusters.json`:
   `bmc_map_file` should point to the correct file path.

</details>

---

## GPU not detected

<details>
<summary>GPU details are missing or show "nvidia_smi_failed"</summary>

**Symptom:** A GPU node does not show GPU details in the node drawer, or the GPU section shows
"nvidia_smi_failed".

**Causes & solutions:**

1. **Slurm Gres doesn't advertise GPUs.** COPS uses Slurm `Gres` as the
   authority on whether GPUs are expected. Check:
   ```bash
   scontrol show node <node> | grep Gres
   ```
   If `Gres` does not contain `gpu:N`, the node is treated as CPU-only and
   the GPU card diagram is not rendered.

2. **nvidia-smi not installed or driver down.** If `Gres` advertises GPUs
   but `nvidia-smi` returns no data, the driver may be down. SSH to the
   node and run `nvidia-smi` manually.

3. **Node was powered off during collection.** GPU telemetry is only
   collected for nodes with IPMI `power=on`. If the node was off during
   the last sweep, GPU data will be `not_collected`. Run Fetch Missing
   Data after powering the node on.

4. **nvidia-smi on CPU nodes.** `nvidia-smi` is installed on CPU nodes
   (common image) and fails with "couldn't communicate with the NVIDIA
   driver." This is **normal** and not a fault — the node correctly shows
   "CPU NODE" with no GPU card diagram.

</details>

---

## SOL payload already active

<details>
<summary>Opening SOL console fails with "SOL payload already active"</summary>

**Symptom:** Clicking "Open Console" in the Maintenance tab returns an error
about an active SOL payload.

**Cause:** Another operator (or a previous session that wasn't properly
closed) has an active SOL session on the same BMC. BMCs typically support
only one active SOL payload at a time.

**Solutions:**

1. **Use the idempotent activate.** COPS's SOL start command first runs
   `sol deactivate` then sleeps 1 second before `sol activate`. This makes
   the Connect button idempotent — pressing it when SOL is already active
   cleanly re-establishes the session. Try clicking "Open Console" again.

2. **Stop the existing session.** If another operator has the session,
   coordinate with them. Clicking "Stop SOL" in COPS runs
   `ipmitool sol deactivate` on the BMC, freeing the serial port.

3. **Stale tmux session.** If a previous COPS session left a tmux session
   running, it may still hold the SOL payload. Check:
   ```bash
   tmux ls | grep cops-sol
   ```
   Kill stale sessions with `tmux kill-session -t cops-sol-<node>`.

</details>

---

## Cache stale

<details>
<summary>Rack view shows "STALE" badge and data is not updating</summary>

**Symptom:** Global/rack freshness indicators show stale or the latest
collection timestamp is not advancing. The app-bar brand mark intentionally
does not show a per-second age counter.

**Causes & solutions:**

1. **Background refresh not running.** Check if `bin/cops-refresh` is
   running:
   ```bash
   pgrep -f cops-refresh
   ```
   If not, click the "Refresh" button in the app bar (requires operator
   role) or restart the Shiny app.

2. **Collection lock stuck.** A previous collection run may have crashed
   without releasing the lock:
   ```bash
   ls <COPS_COLLECTION_DIR>/.collect.lock
   ```
   If the directory exists and the PID in `.collect.lock/pid` is not
   running, remove it:
   ```bash
   rm -r <COPS_COLLECTION_DIR>/.collect.lock
   ```

3. **Slurm head node unreachable.** Check SSH from <COPS_MGMT> to the head node:
   ```bash
   ssh -o BatchMode=yes root@<head_node> echo OK
   ```

4. **Stale data is retained, not zeroed.** By design, stale data keeps its
   value but is relabelled `STALE` with its age. This is correct behavior —
   the last-known-good value is preserved. Run "Fetch Missing Data" to
   refresh.

</details>

---

## Node not in snapshot

<details>
<summary>Clicking a rack slot shows "NOT IN SNAPSHOT"</summary>

**Symptom:** A rack slot is clickable but the drawer shows "NOT IN
SNAPSHOT" instead of telemetry.

**Causes & solutions:**

1. **Node powered off.** If IPMI power = `off`, the node exists in the
   inventory but has no SSH or Slurm data. The drawer shows location info
   from the rack CSV with a "not found in current snapshot" message. This
   is correct behavior for powered-off nodes.

2. **BMC unreachable.** If the BMC is unreachable, IPMI power is `unknown`
   and SSH is `not_attempted_power_unknown`. The node may not appear in
   the merged snapshot at all. Check the IPMI state file for
   `bmc_unreachable` entries.

3. **Node decommissioned.** If the node was removed from Slurm but is still
   in the rack CSV, it will not appear in the snapshot. Remove it from
   `racks.csv` using the "Remove" button in the drawer.

4. **Name form mismatch.** The rack CSV uses legacy names; the snapshot
   uses Slurm names. COPS resolves both forms with `cops_resolve_node()`.
   If the node exists in neither form, it won't appear in the snapshot.
   Verify the rack CSV `hostname` column matches the legacy name.

</details>

---

## Related documentation

- [Data Flow](data-flow.md) — Collection sequence and cache lifecycle
- [Collectors](collectors.md) — State files and error classification
- [IPMI](ipmi.md) — BMC credential handling
- [Configuration](configuration.md) — Environment variables and config paths
