#!/bin/sh
# build-firstboot-hook.sh — emit a /proxmox-first-boot hook that turns a
# freshly installed PVE host into the COPS OS lab layout:
#   SSH key, vmbr0 IPv4, private bridges vmbr1-3, forwarding+NAT+publisher
#   rules, vendored brandkit branding applied to the web shell, and
#   cops-firstboot installed+enabled (converges service
#   CTs once a template is present; publishes AWAITING_TEMPLATE meanwhile).
#
# Usage: build-firstboot-hook.sh PLAN_JSON SSH_PUBKEY OUT [HIGHBAND=ifname:cidr]
set -eu
PLAN=$1; KEYFILE=$2; OUT=$3; HIGHBAND=${4:-}
SRC=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SRC/.." && pwd)
KEY=$(cat "$KEYFILE")

STAGE=$(mktemp -d)
mkdir -p "$STAGE/installer/branding" "$STAGE/firstboot"
cp "$SRC/branding/apply-branding.sh" "$SRC/branding/sync-brandkit.sh" "$SRC/branding/cops-brand.css" "$STAGE/installer/branding/"
cp -r "$SRC/branding/assets" "$STAGE/installer/branding/"
cp "$ROOT/firstboot/cops-firstboot.py" "$ROOT/firstboot/cops-firstboot.service" "$STAGE/firstboot/"
cp "$PLAN" "$STAGE/plan.json"
PAYLOAD=$STAGE/payload.tgz
tar czf "$PAYLOAD" -C "$STAGE" installer firstboot plan.json

{
cat <<'HDR'
#!/bin/sh
# COPS OS first-boot provisioning (generated lab fixture)
mkdir -p /root/.ssh && chmod 700 /root/.ssh
HDR
echo "echo \"$KEY\" >> /root/.ssh/authorized_keys"
cat <<'NET'

# vmbr0 already carries the installer's network config (from-dhcp or
# from-answer). Only when DHCP produced no IPv4 (slirp-style RA gives
# IPv6 only) do we fall back to a static lab address. NAT/DNAT rules
# are needed either way.
if ip -4 addr show dev vmbr0 | grep -q "inet "; then
    echo "firstboot: vmbr0 has IPv4 — leaving installer network config in place" >&2
else
cat >> /etc/network/interfaces <<'EON'
iface vmbr0 inet static
        address 10.0.2.15/24
        gateway 10.0.2.2
        post-up iptables -t nat -C POSTROUTING -s 10.77.0.0/16 -o vmbr0 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s 10.77.0.0/16 -o vmbr0 -j MASQUERADE
        post-up iptables -t nat -C PREROUTING -i vmbr0 -p tcp --dport 443 -j DNAT --to-destination 10.77.10.150:443 2>/dev/null || iptables -t nat -A PREROUTING -i vmbr0 -p tcp --dport 443 -j DNAT --to-destination 10.77.10.150:443
EON
fi
# NAT/DNAT always applied on the live ruleset (config above may be skipped)
iptables -t nat -C POSTROUTING -s 10.77.0.0/16 -o vmbr0 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s 10.77.0.0/16 -o vmbr0 -j MASQUERADE
iptables -t nat -C PREROUTING -i vmbr0 -p tcp --dport 443 -j DNAT --to-destination 10.77.10.150:443 2>/dev/null || iptables -t nat -A PREROUTING -i vmbr0 -p tcp --dport 443 -j DNAT --to-destination 10.77.10.150:443

cat > /etc/network/interfaces.d/cops-lab <<'EON'
auto vmbr1
iface vmbr1 inet static
        address 10.77.10.1/24
        bridge-ports none
        bridge-stp off
        bridge-fd 0

auto vmbr2
iface vmbr2 inet static
        address 10.77.20.1/24
        bridge-ports none
        bridge-stp off
        bridge-fd 0

auto vmbr3
iface vmbr3 inet static
        address 10.77.30.1/24
        bridge-ports none
        bridge-stp off
        bridge-fd 0
EON

echo net.ipv4.ip_forward=1 > /etc/sysctl.d/90-cops-forward.conf
sysctl -w net.ipv4.ip_forward=1 || true
ifreload -a || true

# shared container volumes: labstore NFS — same fstab contract the RHEL
# nodes already use; mount now so cops-firstboot can create volume dirs.
NET
# highband storage NIC (prod): static config embedded per-node — the
# installer only configures the boot NIC, so labstore cannot ride the
# highband link until this stanza exists.
if [ -n "$HIGHBAND" ]; then
    HB_IF=${HIGHBAND%%:*}; HB_CIDR=${HIGHBAND#*:}
    cat <<HBE
cat > /etc/network/interfaces.d/cops-highband <<EON
auto $HB_IF
iface $HB_IF inet static
        address $HB_CIDR
EON
ifup $HB_IF 2>/dev/null || true
HBE
fi
cat <<'NET2'
grep -q "labstore-hs:/mnt/labstore/labdata" /etc/fstab || \
    echo "labstore-hs:/mnt/labstore/labdata /mnt/labdata nfs4 rw,hard,intr,vers=4.2,noac,_netdev 0 0" >> /etc/fstab
mkdir -p /mnt/labdata
mountpoint -q /mnt/labdata || mount /mnt/labdata || true

# --- COPS OS conversion payload ---
mkdir -p /root/cops-os-pkg /etc/cops /usr/local/libexec
NET2
echo "base64 -d <<'COPS_PKG' | tar xzf - -C /root/cops-os-pkg"
base64 "$PAYLOAD"
cat <<'FTR'
COPS_PKG
install -m0755 /root/cops-os-pkg/firstboot/cops-firstboot.py /usr/local/libexec/cops-firstboot
install -m0644 /root/cops-os-pkg/firstboot/cops-firstboot.service /etc/systemd/system/
install -m0644 /root/cops-os-pkg/plan.json /etc/cops/plan.json
sh /root/cops-os-pkg/installer/branding/apply-branding.sh --restart-proxy || true
systemctl daemon-reload
systemctl enable cops-firstboot.service || true
# fully-up ordering makes a plain start safe: converge immediately so a
# fresh node reaches READY/AWAITING_TEMPLATE without a second boot.
systemctl start cops-firstboot.service || true
/usr/local/libexec/cops-firstboot || true
FTR
} > "$OUT"
rm -rf "$STAGE"
chmod +x "$OUT"
echo "hook written: $OUT ($(wc -c < "$OUT") bytes)"
