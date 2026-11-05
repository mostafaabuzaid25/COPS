#!/bin/sh
# COPS OS host conversion — versioned patch of the PVE web shell.
#
# Idempotent; every patched file gets a one-time .cops-orig backup.
#
#   assets   /pve2/css/cops-brand.css + canonical kit assets under
#            /pve2/images/ (cops-logo/mark.svg, favicon.svg/ico,
#            apple-touch-icon.png) — vendored by sync-brandkit.sh from
#            COPS_Brand_Kit_v1.1/
#   tpl      index.html.tpl: "COPS OS" title, COPS favicon, brand.css link,
#            dark theme forced (media="all") so the shell renders COPS-dark
#            regardless of client OS preference
#   js       pvemanagerlib.js: #versioninfo + viewport title -> "COPS OS"
#            proxmoxlib(.min).js: header/login logo -> cops-logo.svg
#   route    pveproxy.pm: /cops/ -> /usr/share/cops/console/
#   console  /usr/share/cops/console/index.html — host status page backed
#            by the live PVE API (stays up while CT 100 is down)
#
# Proxmox attribution stays in page sources, docs, and the logo link
# target; upstream files get only the anchored substitutions below.
# Pass --restart-proxy to restart pveproxy (needed once for /cops/).
set -eu
SRC=$(cd "$(dirname "$0")" && pwd)
PM=/usr/share/pve-manager
PWT=/usr/share/javascript/proxmox-widget-toolkit
TPL=$PM/index.html.tpl
PVELIB=$PM/js/pvemanagerlib.js
PROXY=/usr/share/perl5/PVE/Service/pveproxy.pm

backup() { [ -f "$1.cops-orig" ] || cp -p "$1" "$1.cops-orig"; }

[ -d "$SRC/assets" ] || { echo "run sync-brandkit.sh first — assets/ missing" >&2; exit 1; }

install -m 0644 "$SRC/cops-brand.css" "$PM/css/cops-brand.css"
for A in cops-logo.svg cops-mark.svg favicon.svg favicon.ico apple-touch-icon.png; do
    install -m 0644 "$SRC/assets/$A" "$PM/images/$A"
done

# --- index.html.tpl ---
backup "$TPL"
if ! grep -q 'cops-brand.css' "$TPL"; then
    sed -i 's|\(<link rel="stylesheet"[^>]*theme-\[% theme %\][^>]*>\)|\1\n    <link rel="stylesheet" type="text/css" href="/pve2/css/cops-brand.css?ver=[% version %]" />|' "$TPL"
fi
sed -i 's|Proxmox Virtual Environment|COPS OS|g' "$TPL"
sed -i 's|<link rel="icon" sizes="128x128" href="[^"]*" />|<link rel="icon" type="image/svg+xml" href="/pve2/images/favicon.svg" />|' "$TPL"
sed -i 's|<link rel="apple-touch-icon"[^>]*>|<link rel="apple-touch-icon" href="/pve2/images/apple-touch-icon.png" />|' "$TPL"
sed -i 's|media="(prefers-color-scheme: dark)"|media="all"|' "$TPL"

# --- pvemanagerlib.js: header product slot + viewport title ---
backup "$PVELIB"
sed -i "s|ui.update('Virtual Environment ' + version)|ui.update('COPS OS ' + version)|" "$PVELIB"
sed -i "s|ui.update('Virtual Environment')|ui.update('COPS OS')|" "$PVELIB"
sed -i "s|html: 'Virtual Environment'|html: 'COPS OS'|" "$PVELIB"
sed -i "s|title: 'Proxmox Virtual Environment'|title: 'COPS OS'|" "$PVELIB"
if ! grep -q "text: 'COPS'," "$PVELIB"; then
    sed -i "s|^\( *\)createVM,|\1{ xtype: 'button', text: 'COPS', href: '/cops/', margin: '0 5 0 0', iconCls: 'fa fa-server x-btn-icon-el-default-toolbar-small' },\n\1createVM,|" "$PVELIB"
fi

# --- proxmoxlib: header + login logos (serve variants differ per build) ---
for LIB in "$PWT/proxmoxlib.js" "$PWT/proxmoxlib.min.js"; do
    [ -f "$LIB" ] || continue
    backup "$LIB"
    sed -i "s|/images/proxmox_logo.png|/images/cops-logo.svg|g" "$LIB"
    sed -i "s|/images/proxmox_logo.svg|/images/cops-logo.svg|g" "$LIB"
    sed -i "s|alt: 'Proxmox'|alt: 'COPS OS'|g; s|alt:\"Proxmox\"|alt:\"COPS OS\"|g" "$LIB"
done

# --- /cops/ route + host console assets ---
install -d -m 0755 /usr/share/cops/console
install -m 0644 "$SRC/../../host-console/index.html" /usr/share/cops/console/index.html
backup "$PROXY"
if ! grep -q "add_dirs(\$dirs, '/cops/'" "$PROXY"; then
    sed -i "s|\(add_dirs(\$dirs, '/pve2/js/' => \"\$basedirs->{manager}/js/\");\)|\1\n    add_dirs(\$dirs, '/cops/' => '/usr/share/cops/console/');|" "$PROXY"
fi
if ! grep -q "'/cops/' => { file" "$PROXY"; then
    sed -i "s|\(            '/favicon.ico' => {\)|            '/cops' => { file => '/usr/share/cops/console/index.html' },\n            '/cops/' => { file => '/usr/share/cops/console/index.html' },\n\1|" "$PROXY"
fi

echo "COPS OS host conversion applied (hard-refresh the UI to pick it up)"
[ "${1:-}" = "--restart-proxy" ] && { systemctl restart pveproxy; echo "pveproxy restarted"; } || true
