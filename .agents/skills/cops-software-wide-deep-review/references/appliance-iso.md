# Appliance ISO — build contract and boot evidence

Reference for `bin/cops-iso-build` + `packaging/iso/`. Governs the
`PAYLOAD STAGED`, `ISO BUILT`, `BOOT VERIFIED` release-evidence stages.
Describes the current working tree — re-read `packaging/iso/` before
quoting it (the installer contract is under active change).

## Build modes

| Command | Produces | Requires |
|---|---|---|
| `bin/cops-iso-build --stage-only` | `dist/payload/` tree + `cops-payload.tar.gz` + `*.manifest.json` + kickstart wiring validation | nothing extra — proves what a build *would* ship |
| `bin/cops-iso-build --base <EL9-dvd.iso>` | `dist/COPS-Appliance-<ver>-x86_64.iso` + `SHA256SUMS` + manifest | base ISO file, loop-mount capability (root or FUSE), `xorrisofs`/`genisoimage`/`mkisofs` |
| `bin/cops-iso-build --clean --base ...` | same, staged from `git archive HEAD` (committed state only) | clean commit to pin |

Env overrides: `COPS_ISO_OUT` (output dir, default `dist/`),
`COPS_ISO_WORK` (work dir — set it to inspect/resume a staged tree
instead of a fresh `mktemp`).

## Payload allowlist (what may ship)

The payload is the staged repository tree — `rsync -a --delete` of the
live worktree by default so dev changes land in the next build;
`--clean` pins committed HEAD.

Excluded from staging: `.git`, `dist`, `__pycache__`, `*.pyc`,
`.RData`, `.Rhistory`, `node_modules`, `tests/ui/results`,
`packaging/iso/base`.

**Banned — removed even if staged (never baked into an image):**
`config/site.yml`, `config/node_hosts.json`, `config/secrets.yml`,
`.env`, `.env.local`. Runtime state dirs (`cache`, `data`, `var`,
`run`, `logs`) ship empty.

Deterministic tarball: `tar --sort=name --owner=0 --group=0
--numeric-owner`. Manifest (`*.manifest.json`) records: artifact name,
version (`VERSION` file), `built_utc`, source `{commit, dirty_worktree,
clean_checkout, staged_from}`, payload `{file, sha256, bytes,
file_count}`, `base_iso {path, sha256}` — a dev build is always
identifiable by `dirty_worktree`/`staged_from`.

ISO root layout: `ks.cfg`, `cops-payload.tar.gz`, `post-install.sh`,
`cops-first-boot.{service,sh}`, `cops-setup-tls.service`, optional
`cops-rpms/` (bundled offline RPM set — must be a *complete* dependency
closure or the install dies). Build-time sanity fails the build unless
`ks.cfg` exists, references `cops-payload.tar.gz`, and contains a
`%post` section.

## Kickstart contexts — `%post --nochroot` vs `%post`

`packaging/iso/ks.cfg` uses
**`%post --nochroot --erroronfail --log=/mnt/sysroot/var/log/cops-install.log`**.

- **`%post --nochroot` (what we use)**: runs inside the *installer*
  environment — `/run/install/repo` (the media) is reachable and the
  target root is `/mnt/sysroot`. Every target mutation goes through
  `$ROOT` paths or `chroot $ROOT …`. **A chrooted `%post` can never see
  the media** — that was the original payload-never-installed defect.
  `--erroronfail` makes a payload/R/credential failure a loud install
  failure, not a quiet skip.
- **`%post` (chrooted)**: runs inside the newly installed system with
  `/` = the target. Only appropriate for steps that need no media —
  never fetch the payload or installer files there.
- `%pre` / `%pre-install`: run before partitioning — never put payload
  or persistent state there.

`post-install.sh` is called as `post-install.sh /mnt/sysroot` (with an
inline payload-only fallback in `%post`). Required steps are FATAL
(`die`): missing payload, untar failure, broken bundled-RPM closure
(`rpm --root`, **no `--nodeps`** — a partial offline install is never
silently shipped), missing `Rscript` after the R install attempt,
service-account/directory setup failure, unit install/enable failure,
credential generation failure. It enables exactly two app-facing units —
`cops-first-boot.service` and `cops-setup-tls.service` — both gated on
`SETUP_REQUIRED`, then writes the `SETUP_REQUIRED` marker.

## Resumable phases (where a failed install restarts)

1. **Staging** — idempotent; `--stage-only` recreates `dist/payload/`
   wholesale.
2. **Remaster** — `$WORK` is self-contained; the output ISO is written
   in one xorrisofs pass (no partial artifact in `dist/`).
3. **Anaconda `%post`** — `--erroronfail` + the target-side log at
   `/mnt/sysroot/var/log/cops-install.log`; a FATAL step aborts the
   install visibly rather than shipping a half-configured image.
4. **First boot** — `cops-first-boot.service`
   (`ConditionPathExists=…/SETUP_REQUIRED`, `Restart=on-failure`):
   a. prints the per-install `cops-setup` console credential ONCE to
      `/dev/console` from the transient staged
      `.setup-console-credentials` file, then deletes it
      (never journald/`/etc.issue`/log files);
   b. runs `bin/cops-first-install --skip-services` — **resumable**:
      each of the 13 phases records a marker under
      `$STATE_DIR/phases/.phase-NN-*-done`; finished phases are kept
      and only unfinished ones retry on the next boot (deferred phases
      record no marker; `--fresh` clears markers but preserves CA
      private keys); `cst-*` tokens are sed-redacted out of
      `first-boot.log`;
   c. starts the loopback-only setup wizard (`COPS_SETUP_MODE=1`,
      **127.0.0.1:3838** — never 0.0.0.0). `cops-setup-tls.service`
      (`bin/cops-setup-tls`, stdlib socket+ssl) terminates HTTPS on the
      appliance address `:443` and proxies to the wizard — the only
      external path. The setup-mode Shiny process runs as root (same
      as the production unit — a documented known-limitation per
      `docs/privilege-separation.md`; TLS + the one-time token are the
      boundary).
5. **Activation** — wizard completion drives `setup.json` → `READY`
   and removes the `SETUP_REQUIRED` marker (activation path:
   `bin/cops-setup-activate` contract referenced by the installer);
   both setup units then stay disabled-by-condition on later boots.

## Base image pinning + integrity

- `--base` takes a local EL9/Rocky-family DVD ISO path; the manifest
  records `base_iso.path` **and its sha256** (computed during the
  build) — pin releases to that hash, never to a filename alone.
- `SHA256SUMS` carries both `COPS-Appliance-<ver>-x86_64.iso` and
  `cops-payload.tar.gz` hashes; `implantisomd` (if installed) embeds a
  media check.
- Bootloaders are patched in-place: `isolinux/isolinux.cfg` +
  `EFI/BOOT/grub.cfg` get `inst.ks=cdrom:/ks.cfg inst.stage2=cdrom`
  appended to every kernel line; originals kept as `*.orig`.

## Tools matrix

| Tool | Role | Required? |
|---|---|---|
| `rsync` | stage live worktree into payload-src | default path (absent → use `--clean`) |
| `git archive` | `--clean` staging of committed HEAD | `--clean` only |
| `tar`/`sha256sum`/`python3` | deterministic payload, hashes, manifest | yes |
| `mount -o loop,ro` + `cp -a` | extract the base DVD into a writable tree | full build (root or FUSE loop support) |
| `xorrisofs` (or `genisoimage`/`mkisofs`) | remaster: hybrid ISO with isolinux+El Torito EFI boot images | full build — `dnf install xorriso` |
| `isohybrid --uefi` | post-fix ISO for hybrid BIOS/UEFI boot | optional (skipped if absent) |
| `implantisomd` | embed md5 media checksum | optional |
| `mkksiso` (lorax) | alternative: inject ks.cfg into a vendor boot.iso without full extraction | not used by this script — the manual extract/patch/remaster path is the implemented one |
| `lorax`/`livemedia-creator` | full OS image composition from repos | not used — we remaster a vendor DVD, we do not compose one |

## BOOT VERIFIED vs BLOCKED — what counts

`ISO BUILT` needs the `.iso` + `SHA256SUMS` + manifest naming the exact
base-ISO sha256. `BOOT VERIFIED` additionally requires an **actual boot**
of that ISO (VM or metal):

- Anaconda reaches the storage hub — the kickstart deliberately has no
  `autopart`/`clearpart`, so an explicit operator disk selection is the
  designed gate (no silent disk wipe);
- `%post` log (`/mnt/sysroot/var/log/cops-install.log`, later
  `/var/log/cops-install.log`) shows payload install + unit wiring;
- first boot reaches `SETUP_REQUIRED`: `cops-first-boot.service` and
  `cops-setup-tls.service` active, the `cops-setup` console credential
  printed **once** to `/dev/console`, the wizard reachable at
  `https://<mgmt-ip>/` (loopback Shiny on `127.0.0.1:3838` behind the
  TLS terminator), and **no** collectors/notification workers/public
  units active;
- `/etc/issue` carries the setup URL only — credentials never persist
  to it.

Report `BLOCKED` with the missing prerequisite when: no base ISO is
provided/pinned, `xorrisofs` absent, no loop-mount privilege (extract
manually into `$WORK/base-tree` as the script's error message
suggests), or no boot target (VM/metal) is authorized. Syntax-checking
`ks.cfg`, staging the payload, or building the ISO are **not** boot
evidence — label them `PAYLOAD STAGED`/`ISO BUILT` only.
