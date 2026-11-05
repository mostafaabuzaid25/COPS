# COPS OS source ownership

The existing COPS source stays in its primary checkout. `cops-os/` owns appliance
integration; it must not duplicate the application tree or replace existing
inventory, authentication, worker or telemetry authority.

| Layer | Ownership and change boundary | Maintenance cost |
|---|---|---|
| COPS application and appliance | COPS-owned source, setup, orchestrator, adapter, diagnostics and packaging | Full lifecycle, contract and regression coverage |
| Manager branding | Minimal source patches against exact pve-manager SHA; rebuilt Debian packages | Rebase and visual regression for each supported upstream update |
| Installer branding | Future audited assets/TUI/graphical source patches and rebuilt packages | Boot/installer visual and disk-safety regression for each update |
| Shared UI dependencies | Additional toolkit/theme/assets pins required | License review, version closure and cross-component visual regression |
| Virtualization/storage/cluster/HA engine | Retain upstream behavior and technical identifiers | Compatibility testing; avoid local behavioral forks |

Only `pve-manager-product-title.patch` exists currently. It changes document/workspace
titles; all other branding surfaces are outstanding. No installed vendor files are
edited. No virtualization, storage, cluster, authentication or HA engine patches
are justified or implemented by this audit.

Required notices and corresponding-source obligations must accompany redistributed
artifacts. Package-specific licenses, proprietary dependencies where applicable,
and Proxmox trademark conditions require review before publication. Product branding
must not imply Proxmox endorsement. This document records engineering boundaries,
not a completed legal review.
