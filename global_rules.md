# COPS Global Rules

Canonical user rules for this repository. `AGENTS.md` mirrors this file —
keep both in sync.

## Environment

This is a **production-test environment**. Be conservative with anything
that touches real infrastructure.

## Safety

- **Never reboot any server or VM.**
- **Never shut down or power-cycle any server or VM.**
- Do not run infrastructure-changing tests on other nodes unless
  explicitly approved.

## COPS repository

Normal development inside the COPS repository does **not** require
permission: edit source, create/remove files, refactor, fix bugs, add
features, modify tests, update API code, config/templates, docs, SVG
diagrams. Do not ask permission for normal COPS development work.

## External system changes

Ask permission **before changing anything outside the COPS development
repository**: restart/reload services, modify `/etc`, install/remove/
upgrade system packages, change systemd/firewall/SELinux, change Slurm,
xCAT, LDAP, Kerberos, SSO, nginx, Apache, network, storage, BMC, PDU,
switch, VM, or hypervisor configuration, deploy/replace software on
another server, or execute state-changing API calls against real
infrastructure. Read-only inspection is allowed.

## Git

Do not automatically `git commit` / `push` / `merge` / `rebase`. Make the
changes, show diff/status, leave the final commit to the user unless
explicitly requested.


## Architecture

COPS is **API-first**. Do not reintroduce SSH-based monitoring or
collection when an API exists. SSH terminal functionality stays separate
from normal data collection.

## Documentation

Whenever behavior or architecture changes: update the relevant docs and
affected SVG architecture diagrams.


## Core rule

```text
COPS code change            → proceed
Read-only inspection        → proceed
Real infrastructure change  → ask permission
Reboot/shutdown             → never
Git commit/push             → never automatically
```
