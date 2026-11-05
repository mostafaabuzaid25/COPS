# Proxmox patch strategy

Patch source before package compilation. Never replace strings in arbitrary installed
JavaScript or silently overwrite package changes. Pin the complete source and binary
closure before release, retaining notices, API identifiers, cookies, permissions and
recovery paths.

`cops-os/upstream/patches/pve-manager-product-title.patch` changes only the HTML page
title and Ext JS workspace title. `verify-patches.py` retrieves the two affected
files at the recorded manager SHA, checks their inspection SHA-256 digests, performs
a zero-fuzz dry run, applies the patch in disposable scratch storage, and checks both
resulting title strings. It neither installs nor publishes a package. This evidence
is source patch compatibility only; full UI rebranding is NOT VERIFIED.

For every future patch, record purpose, upstream revision, affected package,
source file paths, license/attribution impact, compatibility risk and recurring
maintenance cost. Add exact output assertions and patch-application tests. Branding
must not alter authorization, API paths or low-level VM/storage/cluster behavior.

On upstream update: explicitly refresh pins, review diffs and dependencies, regenerate
inspection evidence, rebase patches, rebuild signed packages, run isolated integration,
installer and full browser visual regression, then update the supported-release
matrix. Reject mismatched pins or content hashes. There is no automatic fallback to
patching an installed package when a source patch conflicts.

The title patch has low textual maintenance cost but remains dependent on frontend
package layout and toolkit integration. Complete login, header/logo, dialogs, themes,
installer and recovery branding will have higher visual-regression cost. Those patches
are not implemented; no full branding or upgrade-compatibility claim is warranted.
