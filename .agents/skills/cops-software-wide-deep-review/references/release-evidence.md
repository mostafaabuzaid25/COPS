# Release evidence — the six stages and honest vocabulary

Reference for reporting software/release status. Each stage is a
distinct bar: earlier stages never substitute for later ones, and a
later stage cannot be claimed from earlier evidence.

## The six stages

| Stage | Acceptance criteria (what must be true) | Artifact that counts as proof |
|---|---|---|
| **1. SOURCE VERIFIED** | On the recorded `main` SHA: parse checks, affected unit tests, API/integration tests, browser-fixture suite, software-wide regression, `bin/cops-sanity-check` all executed and green | command lines + PASS output + assertion counts + test logs |
| **2. PAYLOAD STAGED** | `bin/cops-iso-build --stage-only` (or full build staging) produces `dist/payload/` + manifest recording commit/dirty/`staged_from`/payload sha256/file count; ks.cfg wiring checks pass | `tests/test-iso-stage.sh` output, `*.manifest.json`, payload listing |
| **3. ISO BUILT** | Full `--base` build emits `COPS-Appliance-<ver>-x86_64.iso` + `SHA256SUMS` + manifest with the base-ISO sha256 | the `.iso`, `SHA256SUMS`, manifest |
| **4. BOOT VERIFIED** | The built ISO actually boots to the Anaconda storage hub (designed interactive disk selection), `%post` log shows payload install, first boot reaches `SETUP_REQUIRED` with only `cops-first-boot.service` active | boot log/`/var/log/cops-install.log`, `systemctl` state, console/`/etc/issue` credential evidence |
| **5. SETUP VERIFIED** | Wizard token gate validates, every section saves through real services (or honestly skips), admin bootstrap round-trips via `auth-setup-bootstrap`, `setup.json` completes + token burned, normal units activate | `setup.json` state, audit entries (`setup_*`), active-unit list, fixture wizard run |
| **6. DEPLOYED** | A *separately authorized* release published the tested build through the existing deployment path; served build SHA/fingerprint == tested SHA; authenticated **read-only** browser confirms login, WebSocket, tabs in both themes at the approved app URL | deployed-revision evidence, observation log/screens, URL + date |

## Status vocabulary (use exactly)

| Label | Meaning |
|---|---|
| `PASS` / `FAIL` | stage ran; criteria met / not met |
| `BLOCKED` | stage cannot run — name the missing prerequisite (approval, access, tool, base ISO, boot target) |
| `NOT RUN` | stage not attempted — say why |
| `IMPLEMENTED` | code exists in the repository |
| `TESTED` | automated fixture evidence exists for the recorded SHA |
| `VERIFIED` | the stage's own evidence exists — specify which stage |
| `NOT VERIFIED` | required automated evidence was not obtained |
| `PARTIALLY VERIFIED` / `VERIFICATION INCOMPLETE` | required integration/full-app evidence could not run |
| `NOT DEPLOYED` | no authorized release happened |
| `IMPLEMENTED IN REPOSITORY — URL DELIVERY BLOCKED` | fixture-verified work exists but release/browser access is missing — report blocker + tested SHA + coverage |

Banned substitutions: staged payload ≠ ISO; syntax/`ks.cfg` checks ≠
boot; ISO file ≠ boot; first-boot unit running ≠ setup complete;
screenshots or a GitHub commit ≠ deployment; "should work"/"appears
wired"/"likely fixed" are never evidence. `DONE`, `COMPLETE`, `FIXED`,
`PRODUCTION READY` require the full applicable ladder per RULE.md
§§17, 22-24.
