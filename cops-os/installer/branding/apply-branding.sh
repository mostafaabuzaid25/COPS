#!/bin/sh
# COPS OS host branding — versioned patch of the PVE web shell.
# Adds /pve2/css/cops-brand.css + /pve2/images/cops-mark.svg and patches
# index.html.tpl (title, icon, one stylesheet link). Proxmox attribution
# and technical identifiers remain intact; upstream files are not edited
# beyond the two template substitutions below.
set -eu
SRC=$(cd "$(dirname "$0")" && pwd)
PM=/usr/share/pve-manager
TPL=$PM/index.html.tpl

install -m 0644 "$SRC/cops-brand.css" "$PM/css/cops-brand.css"
install -m 0644 "$SRC/cops-mark.svg" "$PM/images/cops-mark.svg"

if ! grep -q 'cops-brand.css' "$TPL"; then
    sed -i 's|\(<link rel="stylesheet"[^>]*theme-\[% theme %\][^>]*>\)|\1\n    <link rel="stylesheet" type="text/css" href="/pve2/css/cops-brand.css?ver=[% version %]" />|' "$TPL"
fi
sed -i 's|Proxmox Virtual Environment|COPS OS|g' "$TPL"
if ! grep -q 'cops-mark.svg' "$TPL"; then
    sed -i 's|/pve2/images/logo-128.png|/pve2/images/cops-mark.svg|g' "$TPL"
fi
echo "COPS OS branding applied to $TPL"
