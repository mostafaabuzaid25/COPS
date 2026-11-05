#!/bin/sh
# Vendors canonical COPS brand assets from the Brand Kit into this
# package. Source of truth: COPS_Brand_Kit_v1.1/ at the repo root
# (also mirrored under www/brand/). Re-run after a kit update; the
# vendored copies under assets/ keep the package installable without
# the app tree.
set -eu
SRC=$(cd "$(dirname "$0")" && pwd)
KIT=${1:-"$(cd "$SRC/../../.." && pwd)/COPS_Brand_Kit_v1.1"}
[ -d "$KIT" ] || { echo "brandkit not found: $KIT" >&2; exit 1; }
DEST=$SRC/assets
install -d -m 0755 "$DEST"
# Header/login slots -> canonical horizontal logo; PNG for Ext.Img
# slots (SVG didn't render reliably in the fixed-size header slot).
install -m 0644 "$KIT/logos/svg/cops-logo-horizontal-dark.svg" "$DEST/cops-logo.svg"
install -m 0644 "$KIT/logos/png/cops-logo-horizontal-1800.png" "$DEST/cops-logo.png"
# Generic mark -> icon/panel slots.
install -m 0644 "$KIT/logos/svg/cops-mark.svg" "$DEST/cops-mark.svg"
# Favicon trio per kit guidance (svg first, ico fallback, apple-touch png).
install -m 0644 "$KIT/favicon/favicon.svg" "$DEST/favicon.svg"
install -m 0644 "$KIT/favicon/favicon.ico" "$DEST/favicon.ico"
install -m 0644 "$KIT/favicon/apple-touch-icon.png" "$DEST/apple-touch-icon.png"
echo "vendored $(basename "$KIT") -> $DEST"
