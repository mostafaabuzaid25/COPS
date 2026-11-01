#!/usr/bin/env bash
# =============================================================================
# packaging/iso/img-build.sh — COPS appliance RAW DISK IMAGE builder.
#
# Runs on lab4 (the build host).  BaseOS/AppStream are consumed over HTTP
# from the xCAT master; the COPS media inputs (payload, cops-rpms bundle,
# r-library, units, post-install.sh) live in a local staging dir, and the
# xCAT postscript tree + an R-4.5.3 donor library are staged alongside.
# hpcmgmt1's only role is to SERVE the finished .raw.gz and provision nodes.
#
# Emits: $BUILD/cops-node-<ver>-x86_64.raw.gz — a self-contained bootable
# disk image (GPT: bios_grub + ESP + xfs root, BIOS+UEFI) that the flinger
# kickstart (ks-img-flinger.cfg) dd's straight to the node's disk.  No
# anaconda package phase; every node boots the SAME bits.
#
# Contract parity with the kickstart path is kept by running the unchanged
# post-install.sh against the image rootfs (payload, bundle goals, r-library,
# dep preflight, users, first-boot units, SETUP_REQUIRED).  The per-install
# console credential is then UNSTAGED — the flinger regenerates it per node,
# so no shared secret is baked into a cloned image.
#
# Environment (sane defaults for the site):
#   COPS_OS_VER      target OS major     (9 — el8 supported via =8)
#   COPS_MEDIA_DIR   local media dir     ($BUILD/media)
#   COPS_BASEOS_URL  BaseOS repo URL     (http://<xcat>/install/rhels9.8.0/x86_64/BaseOS)
#   COPS_APPSTR_URL  AppStream repo URL  (…/AppStream)
#   COPS_EPEL_URL    EPEL repo URL       (needed only for CRAN-adjacent RPMs)
#   COPS_CUDA_URL    NVIDIA cuda repo    (driver/DKMS set)
#   COPS_IMG_BUILD   build workspace     (/mnt/labdata/cops-img)
#   COPS_IMG_VER     image version       (1.0.0)
#   COPS_XCAT_MASTER xCAT mgmt address   (192.168.207.215)
#   COPS_IMG_AUTHKEY operator pubkey     (/root/.ssh/id_rsa.pub)
#   COPS_OLLAMA_SRC  ollama payload dir  (/opt/cops-media/ollama — bin/ lib/ models/)
#   COPS_POSTSCRIPTS xCAT postscript dir ($BUILD/postscripts)
#   COPS_R_DONOR     R donor lib         (/usr/lib64/R/library — same R as target)
# =============================================================================
set -euo pipefail

OS_VER="${COPS_OS_VER:-9}"
OS_STR="${COPS_OS_STR:-rhels9.8.0}"
BUILD="${COPS_IMG_BUILD:-/mnt/labdata/cops-img}"
MEDIA="${COPS_MEDIA_DIR:-$BUILD/media}"
APPL_URL="${COPS_APPL_URL:-http://192.168.207.215/install/${OS_STR}/x86_64}"
BASEOS_URL="${COPS_BASEOS_URL:-$APPL_URL/BaseOS}"
APPSTR_URL="${COPS_APPSTR_URL:-$APPL_URL/AppStream}"
EPEL_URL="${COPS_EPEL_URL:-https://dl.fedoraproject.org/pub/epel/${OS_VER}/Everything/x86_64}"
CUDA_URL="${COPS_CUDA_URL:-https://developer.download.nvidia.com/compute/cuda/repos/rhel${OS_VER}/x86_64}"
VER="${COPS_IMG_VER:-1.0.0}"
XCAT_MASTER="${COPS_XCAT_MASTER:-192.168.207.215}"
AUTHKEY="${COPS_IMG_AUTHKEY:-/root/.ssh/id_rsa.pub}"
OLLAMA_SRC="${COPS_OLLAMA_SRC:-/opt/cops-media/ollama}"
POSTSCRIPTS="${COPS_POSTSCRIPTS:-$BUILD/postscripts}"
R_DONOR="${COPS_R_DONOR:-/usr/lib64/R/library}"

# The chroot/package work MUST be a real filesystem — NFS carries neither
# file capabilities (cap_set_file) nor security.selinux.  Inputs, media and
# the .gz deliverable live on $BUILD (labdata); scratch stays local.
WORK="${COPS_IMG_WORK:-/tmp/cops-img-work}"
ROOT="$WORK/root"
RAW_DIR="${COPS_IMG_RAW_DIR:-$WORK}"
RAW="$RAW_DIR/cops-node-${VER}-x86_64.raw"
OUT_GZ="$BUILD/cops-node-${VER}-x86_64.raw.gz"

say() { echo "[img-build] $*"; }
die() { echo "[img-build] FATAL: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "must run as root"
for t in dnf losetup sfdisk mkfs.xfs mkfs.vfat rsync Rscript pigz; do
  command -v "$t" >/dev/null || die "missing tool: $t"
done
curl -sfI --max-time 15 "$BASEOS_URL/repodata/repomd.xml"  >/dev/null || die "BaseOS repo unreachable: $BASEOS_URL"
curl -sfI --max-time 15 "$APPSTR_URL/repodata/repomd.xml" >/dev/null || die "AppStream repo unreachable: $APPSTR_URL"
curl -sfI --max-time 15 "$EPEL_URL/repodata/repomd.xml"   >/dev/null || die "EPEL repo unreachable: $EPEL_URL"
curl -sfI --max-time 15 "$CUDA_URL/repodata/repomd.xml"   >/dev/null || die "CUDA repo unreachable: $CUDA_URL"
[ -f "$MEDIA/cops-payload.tar.gz" ] || die "payload missing from $MEDIA"
[ -f "$MEDIA/post-install.sh" ]     || die "post-install.sh missing from $MEDIA"
[ -d "$POSTSCRIPTS" ] || die "xCAT postscripts missing: $POSTSCRIPTS"
[ -d "$R_DONOR" ]     || die "R donor library missing: $R_DONOR"

# -----------------------------------------------------------------------------
say "phase 1: rootfs via dnf --installroot"
# Same package contract as ks-http.cfg %packages plus the boot/base pieces
# anaconda normally pulls itself (kernel, bootloader, NM, sshd, selinux).
# -----------------------------------------------------------------------------
mkdir -p "$ROOT"
# --disablerepo='*' keeps lab4's satellite host repos out of the
# transaction and --setopt=exclude= lifts the site's kernel* dnf.conf
# protection — the image resolves strictly from the declared repo set:
# frozen site media (priority) + EPEL + NVIDIA cuda for the extras.
dnf --installroot="$ROOT" --releasever=$OS_VER install -y \
    --nogpgcheck \
    --disablerepo='*' --enablerepo=baseos,appstream,bepel,bcuda \
    --setopt=exclude= \
    --repofrompath="baseos,$BASEOS_URL" \
    --repofrompath="appstream,$APPSTR_URL" \
    --repofrompath="bepel,$EPEL_URL" \
    --repofrompath="bcuda,$CUDA_URL" \
    --setopt=baseos.priority=50 --setopt=appstream.priority=50 \
    --setopt=bepel.priority=90 --setopt=bcuda.priority=90 \
    @core kernel kernel-devel dracut \
    grub2-pc grub2-tools-minimal grub2-efi-x64 grub2-efi-x64-modules shim-x64 \
    NetworkManager openssh-server selinux-policy-targeted policycoreutils \
    xfsprogs dosfstools parted ethtool dkms audit rsyslog \
    tar gzip openssl curl sqlite python3 rsync iproute iputils sudo \
    firewalld shadow-utils passwd git jq tmux net-snmp-utils \
    openssh-clients logrotate chrony wget \
    gcc make binutils elfutils-libelf-devel patch \
    R-core freeipmi python3-websockify novnc libsodium libssh \
  || die "installroot package install failed"

# NVIDIA driver — pin the site's 570 LTSB stream (rh9gpu convention).  The
# unversioned/latest branch is 615+, which dropped Pascal (GP100 P100) —
# nvidia-driver:570-dkms resolves the matching kmod + userspace from the
# module metadata, same mechanism the site postscript uses on live nodes.
dnf --installroot="$ROOT" --releasever=$OS_VER module install -y nvidia-driver:570-dkms \
    --nogpgcheck \
    --disablerepo='*' --enablerepo=baseos,appstream,bepel,bcuda \
    --repofrompath="baseos,$BASEOS_URL" \
    --repofrompath="appstream,$APPSTR_URL" \
    --repofrompath="bepel,$EPEL_URL" \
    --repofrompath="bcuda,$CUDA_URL" \
    --setopt=exclude= \
  || die "nvidia-driver:570-dkms module install failed"
dnf --installroot="$ROOT" --releasever=$OS_VER install -y \
    --nogpgcheck \
    --disablerepo='*' --enablerepo=baseos,appstream,bepel,bcuda \
    --repofrompath="baseos,$BASEOS_URL" \
    --repofrompath="appstream,$APPSTR_URL" \
    --repofrompath="bepel,$EPEL_URL" \
    --repofrompath="bcuda,$CUDA_URL" \
    --setopt=exclude= \
    nvidia-modprobe nvidia-persistenced \
  || die "nvidia companion package install failed"

KVER="$(ls "$ROOT/boot" | sed -n 's/^vmlinuz-\(.*\)/\1/p' | sort -V | tail -1)"
[ -n "$KVER" ] || die "no kernel installed in rootfs"
say "  kernel: $KVER"

# cops-setup must exist BEFORE post-install.sh — it chpasswds the account
# (kickstart's 'user --name=cops-setup' equivalent).  Locked until the
# flinger stamps the per-node password at deploy time.
chroot "$ROOT" sh -c 'id cops-setup >/dev/null 2>&1 || useradd -m -G wheel -c "COPS Setup" cops-setup; usermod -L cops-setup' \
  || die "cops-setup account creation failed"

# -----------------------------------------------------------------------------
say "phase 2: R site-library — build to deps.txt coverage from donor"
# The donor (R version identical to the target's) is authoritative — the
# stage is built FROM it, not topped up: mixing .so builds across OS/R
# versions ships subtle linkage breakage.  The vendored archive only fills
# packages the donor genuinely lacks.
# -----------------------------------------------------------------------------
RLIB_STAGE="$WORK/rlib-stage/library"
rm -rf "$WORK/rlib-stage" "$WORK/rlib-archive"; mkdir -p "$RLIB_STAGE"
[ -f "$MEDIA/r-library.tar.gz" ] && \
  mkdir -p "$WORK/rlib-archive" && \
  tar -C "$WORK/rlib-archive" -xzf "$MEDIA/r-library.tar.gz" || true
REQ_RLIBS="$(awk '
  /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
  { sub(/#.*/, ""); gsub(/\\/, "")
    if ($1 ~ /^(dvd|rpm|rlib):$/) { g = substr($1,1,length($1)-1); $1="" }
    if (g == "rlib") for (i=1;i<=NF;i++) printf "%s ", $i }' "$MEDIA/deps.txt")"
[ -n "$REQ_RLIBS" ] || die "no rlib: group in $MEDIA/deps.txt"
PKGS="$REQ_RLIBS" STAGE="$RLIB_STAGE" SRC="$R_DONOR" ARCLIB="$BUILD/rlib-archive" Rscript --vanilla - <<'RS'
pkgs <- strsplit(Sys.getenv("PKGS"), "\\s+")[[1]]
pkgs <- pkgs[nzchar(trimws(pkgs))]
lib  <- Sys.getenv("STAGE")
src  <- Sys.getenv("SRC")
arc  <- Sys.getenv("ARCLIB")   # extracted vendored archive, may not exist
sysip <- installed.packages(lib.loc = src)
avail <- sysip[, "Package"]
# base-priority pkgs (methods/utils/stats/tools/...) ship with R-core in the
# image — exclude them from both the copy and the miss check.
basep <- rownames(sysip)[!is.na(sysip[, "Priority"]) & sysip[, "Priority"] == "base"]
closure <- unique(c(pkgs, unlist(
  tools::package_dependencies(pkgs, db = sysip,
    which = c("Depends","Imports","LinkingTo"), recursive = TRUE))))
need <- setdiff(closure, basep)
have <- rownames(installed.packages(lib.loc = lib))
todo <- setdiff(need, have)
from_donor <- intersect(todo, avail)
for (p in from_donor) file.copy(file.path(src, p), lib, recursive = TRUE)
left <- setdiff(todo, avail)
cat("closure:", length(closure), " donor:", length(from_donor),
    " archive-needed:", paste(left, collapse=" "), "\n")
if (length(left)) {
  arcip <- if (dir.exists(arc))
    rownames(installed.packages(lib.loc = file.path(arc, "library"))) else character(0)
  for (p in left) {
    if (!(p %in% arcip))
      stop("neither donor nor archive satisfy: ", p)
    file.copy(file.path(arc, "library", p), lib, recursive = TRUE)
  }
}
RS
chmod -R a+rX "$RLIB_STAGE"
mkdir -p "$MEDIA"; tar -C "$WORK/rlib-stage" -czf "$MEDIA/r-library.tar.gz" library
say "  r-library.tar.gz rebuilt ($(tar -tzf "$MEDIA/r-library.tar.gz" | cut -d/ -f2 | sort -u | wc -l) pkgs)"

# -----------------------------------------------------------------------------
say "phase 3: post-install.sh contract against rootfs"
# MEDIA is already the assembled staging dir (payload, units, first-boot
# hook, deps manifest, the phase-2-fixed R archive, createrepo'd bundle) —
# run the installer against it directly.
# -----------------------------------------------------------------------------
COPS_INSTALL_MEDIA="$MEDIA" COPS_OS_RELEASE="$OS_VER" bash "$MEDIA/post-install.sh" "$ROOT" \
  || die "post-install.sh failed in rootfs"
# A cloned image must not carry ONE baked credential — the flinger
# regenerates it on each node (same on-machine generation contract).
rm -f "$ROOT/var/lib/cops-ops-state/.setup-console-credentials" \
      "$ROOT/var/lib/cops-ops-state/.growroot-done"

# -----------------------------------------------------------------------------
say "phase 4: operator SSH access (key-only)"
# -----------------------------------------------------------------------------
[ -f "$AUTHKEY" ] || die "authkey missing: $AUTHKEY"
mkdir -p "$ROOT/root/.ssh"; chmod 700 "$ROOT/root/.ssh"
cp "$AUTHKEY" "$ROOT/root/.ssh/authorized_keys"; chmod 600 "$ROOT/root/.ssh/authorized_keys"
sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin prohibit-password/' "$ROOT/etc/ssh/sshd_config"
ln -sf /usr/lib/systemd/system/sshd.service \
       "$ROOT/etc/systemd/system/multi-user.target.wants/sshd.service"
# post-install.sh set a build-time password on cops-setup — re-lock it so
# the image ships with NO usable password; the flinger's per-node chpasswd
# is the only unlock.
chroot "$ROOT" usermod -L cops-setup 2>/dev/null || true

# -----------------------------------------------------------------------------
say "phase 5: xCAT postboot framework (ipcomprhx path)"
# Mirrors post.xcat.ng's staging end-state: /xcatpost helpers, /opt/xcat
# runners, xcatinfo, mypostscript.post (install-path list = postbootscripts
# only), and the xcatpostinit1 oneshot that executes them at every boot —
# exactly like a diskful xCAT node.
# -----------------------------------------------------------------------------
mkdir -p "$ROOT/opt/xcat" "$ROOT/xcatpost" "$ROOT/var/log/xcat"
cp -a "$POSTSCRIPTS/." "$ROOT/xcatpost/"
find "$ROOT/xcatpost" -maxdepth 1 ! -name 'xcatpost' ! -name '_xcat' \
     ! -name '_ssh' ! -name 'ca' ! -name 'hostkeys' -exec chmod +x {} +
cp "$POSTSCRIPTS/xcatdsklspost"  "$ROOT/opt/xcat/"
cp "$POSTSCRIPTS/xcatinstallpost" "$ROOT/opt/xcat/"
cp "$POSTSCRIPTS/xcatpostinit1.install" "$ROOT/opt/xcat/xcatpostinit1"
# Guard the updateflag.awk calls: xcat's own deployment-complete cleanup can
# empty /xcatpost, and without the guard the service dies 127 before it can
# re-download the postscript set.
sed -i 's|&&  */xcatpost/updateflag.awk|\&\& [ -x /xcatpost/updateflag.awk ] \&\& /xcatpost/updateflag.awk|g' \
    "$ROOT/opt/xcat/xcatpostinit1"
chmod +x "$ROOT/opt/xcat/"*
cat > "$ROOT/opt/xcat/xcatinfo" <<EOF
XCATSERVER=$XCAT_MASTER
INSTALLDIR=/install
HTTPPORT=80
REBOOT=FALSE
EOF

# mypostscript / mypostscript.post — runnable postbootscript list in the
# transformed format post.xcat.ng produces (env + run_ps + run_ps calls).
# NODE/MACADDRESS are per-node placeholders the flinger bakes at deploy.
cat > "$ROOT/xcatpost/mypostscript.core" <<'EOF'
NODE='__NODE__'
MASTER_IP='__XCATMASTER__'
MACADDRESS='__MAC__'
OSVER='__OSSTR__'
PROVMETHOD='install'
XCATSERVER='__XCATMASTER__:3001'
INSTALLDIR='/install'
HTTPPORT='80'
NODESTATUS='1'
RUNBOOTSCRIPTS='1'
export NODE MASTER_IP MACADDRESS OSVER PROVMETHOD XCATSERVER INSTALLDIR HTTPPORT NODESTATUS RUNBOOTSCRIPTS
. /xcatpost/xcatlib.sh
return_value=0
run_ps () {
    local ret_local=0
    mkdir -p "/var/log/xcat"
    local logfile="/var/log/xcat/xcat.log"
    local scriptype=$1
    shift;
    [ -z "$scriptype" ] && scriptype="postscript"
    log_label="xcat.deployment."$scriptype
    if [ -f $1 ]; then
        msgutil_r "$MASTER_IP" "info" "Running $scriptype: $1" "$logfile" "$log_label"
        ./$@ 2>&1
        ret_local=$?
        [ "$ret_local" -ne "0" ] && return_value=$ret_local
        msgutil_r "$MASTER_IP" "info" "$scriptype $1 return with $ret_local" "$logfile" "$log_label"
    else
        msgutil_r "$MASTER_IP" "error" "$scriptype $1 does NOT exist." "$logfile" "$log_label"
        return_value=-1
    fi
    return 0
}
cd /xcatpost
export PATH="$PATH:/xcatpost"
run_ps postscript rh9general
run_ps postbootscript ipcomprhx
exit $return_value
EOF
sed "s/__XCATMASTER__/$XCAT_MASTER/g; s/__OSSTR__/$OS_STR/g" "$ROOT/xcatpost/mypostscript.core" \
    > "$ROOT/xcatpost/mypostscript"
cp "$ROOT/xcatpost/mypostscript" "$ROOT/xcatpost/mypostscript.post"
chmod 700 "$ROOT/xcatpost/mypostscript" "$ROOT/xcatpost/mypostscript.post"

cat > "$ROOT/etc/systemd/system/xcatpostinit1.service" <<'EOF'
[Unit]
Description=xcat service on compute node, the framework to run postbootscript and update node status
After=network.target rsyslog.service

[Service]
Type=oneshot
ExecStart=/opt/xcat/xcatpostinit1 start
ExecStop=/opt/xcat/xcatpostinit1 stop
StandardOutput=null
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/xcatpostinit1.service \
       "$ROOT/etc/systemd/system/multi-user.target.wants/xcatpostinit1.service"

# Static name map — self-resolution (flinger writes /etc/hostname) and the
# postboot scripts' reach to the master never depend on external DNS.
cat >> "$ROOT/etc/hosts" <<EOF
$XCAT_MASTER hpcmgmt1 hpcmgmt1.priv.cwru.edu
192.168.196.43  cops-mgm1
192.168.196.47  cops-mgm2
192.168.196.141 cops-mgm3
EOF

# -----------------------------------------------------------------------------
say "phase 6: ollama (AI provider payload — binary + libs + models)"
# -----------------------------------------------------------------------------
if [ -d "$OLLAMA_SRC/bin" ]; then
  mkdir -p "$ROOT/opt/ollama"
  cp -a "$OLLAMA_SRC/bin" "$OLLAMA_SRC/lib" "$ROOT/opt/ollama/" 2>/dev/null || true
  [ -d "$OLLAMA_SRC/models" ] && cp -a "$OLLAMA_SRC/models" "$ROOT/opt/ollama/"
  cat > "$ROOT/etc/systemd/system/cops-ollama.service" <<'EOF'
[Unit]
Description=Ollama inference service (COPS AI provider)
After=network.target

[Service]
Type=simple
ExecStart=/opt/ollama/bin/ollama serve
Environment=OLLAMA_HOST=0.0.0.0:11434
Environment=OLLAMA_MODELS=/opt/ollama/models
Environment=HOME=/opt/ollama
Restart=on-failure
RestartSec=5s
User=root

[Install]
WantedBy=multi-user.target
EOF
  ln -sf /etc/systemd/system/cops-ollama.service \
         "$ROOT/etc/systemd/system/multi-user.target.wants/cops-ollama.service"
  say "  ollama staged: $(du -sh "$ROOT/opt/ollama" | cut -f1)"
else
  say "  no ollama payload at $OLLAMA_SRC — skipped"
fi

# -----------------------------------------------------------------------------
say "phase 7: system config + growroot oneshot"
# -----------------------------------------------------------------------------
chroot "$ROOT" sh -c '
  ln -sf /usr/share/zoneinfo/America/New_York /etc/localtime
  echo "LANG=en_US.UTF-8" > /etc/locale.conf
  systemctl enable chronyd rsyslog firewalld 2>/dev/null || true
  firewall-offline-cmd --permanent --add-service=https 2>/dev/null || true
'
# Serial console for iDRAC SOL (xCAT convention: ttyS0 @115200) — the kernel
# cmdline in grub.cfg carries console= params; serial-getty follows them.

# Expand the rootfs to the whole disk on first boot (cloned image lands on
# a much larger physical disk than the sparse build).
cat > "$ROOT/etc/systemd/system/cops-growroot.service" <<'EOF'
[Unit]
Description=COPS grow root filesystem to disk size (first boot)
After=local-fs.target
Before=xcatpostinit1.service
ConditionPathExists=!/var/lib/cops-ops-state/.growroot-done

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'SRC=$(findmnt -n -o SOURCE /) && { if [ -f "/sys/class/block/$${SRC##*/}/partition" ]; then PART=$(cat "/sys/class/block/$${SRC##*/}/partition"); DISK=/dev/$(lsblk -no PKNAME "$SRC"); /usr/sbin/parted -s "$DISK" resizepart "$PART" 100% || true; /usr/sbin/partprobe "$DISK" || true; fi; } && /usr/sbin/xfs_growfs / && mkdir -p /var/lib/cops-ops-state && touch /var/lib/cops-ops-state/.growroot-done'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/cops-growroot.service \
       "$ROOT/etc/systemd/system/multi-user.target.wants/cops-growroot.service"

# -----------------------------------------------------------------------------
say "phase 8: NVIDIA DKMS — build kernel module against image kernel"
# -----------------------------------------------------------------------------
mount --bind /dev  "$ROOT/dev"
mount --bind /proc "$ROOT/proc"
mount --bind /sys  "$ROOT/sys"
chroot "$ROOT" sh -c "dkms autoinstall -k $KVER" \
  || say "  WARN: dkms autoinstall reported failure — nvidia module may need first-boot build"
umount "$ROOT/sys" "$ROOT/proc" 2>/dev/null || true
umount "$ROOT/dev" 2>/dev/null || umount -l "$ROOT/dev" || true

# -----------------------------------------------------------------------------
say "phase 9: clone-clean — no per-machine state survives the image"
# -----------------------------------------------------------------------------
> "$ROOT/etc/machine-id"
rm -f "$ROOT/var/lib/dbus/machine-id" "$ROOT/etc/ssh"/ssh_host_* \
      "$ROOT"/root/.bash_history "$ROOT"/root/.ssh/known_hosts 2>/dev/null
rm -rf "$ROOT"/var/log/* "$ROOT"/tmp/* "$ROOT"/var/tmp/* 2>/dev/null
mkdir -p "$ROOT/var/log/xcat"
chroot "$ROOT" sh -c 'dnf clean all 2>/dev/null; rm -rf /var/cache/dnf /var/cache/yum' || true
rm -f "$ROOT/etc/hostname" "$ROOT/etc/resolv.conf"

# -----------------------------------------------------------------------------
say "phase 10: SELinux relabel of the composed tree"
# -----------------------------------------------------------------------------
chroot "$ROOT" setfiles -q \
  /etc/selinux/targeted/contexts/files/file_contexts / \
  || say "  WARN: setfiles incomplete — first boot may autorelabel"

# -----------------------------------------------------------------------------
say "phase 11: assemble raw image (GPT: bios_grub + ESP + xfs root)"
# -----------------------------------------------------------------------------
IMG_SZ="${COPS_IMG_SIZE:-20G}"
rm -f "$RAW"; truncate -s "$IMG_SZ" "$RAW"
sfdisk "$RAW" <<EOF
label: gpt
unit: sectors
start=2048, size=2048, type=21686148-6449-6E6F-744E-656564454649, name="biosboot"
start=4096, size=409600, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="ESP"
start=413696, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="root"
EOF
LOOP="$(losetup -fP --show "$RAW")"
trap 'losetup -d "$LOOP" 2>/dev/null || true' EXIT
sleep 1; ls "${LOOP}p"* >/dev/null || die "loop partitions missing"
mkfs.vfat -n ESP "${LOOP}p2" >/dev/null
# bigtime/inobtcount are el9 mkfs defaults the el8 kernel cannot mount.
mkfs.xfs -f -L root -m bigtime=0 -m inobtcount=0 "${LOOP}p3" >/dev/null

MNT="$WORK/mnt"; mkdir -p "$MNT"
mount "${LOOP}p3" "$MNT"; mkdir -p "$MNT/boot/efi"; mount "${LOOP}p2" "$MNT/boot/efi"
# /boot/efi excluded whole (mountpoint): it's the vfat ESP — no xattrs —
# and its contents are copied by the plain -rt pass below.
rsync -aAXH --numeric-ids --exclude='/dev/*' --exclude='/proc/*' --exclude='/sys/*' \
      --exclude='/boot/efi' \
      "$ROOT"/ "$MNT"/
# ESP is vfat — plain copy, no xattrs
rsync -rt "$ROOT"/boot/efi/ "$MNT"/boot/efi/ 2>/dev/null || true

ROOT_UUID="$(blkid -s UUID -o value "${LOOP}p3")"
ESP_UUID="$(blkid -s UUID -o value "${LOOP}p2")"
mkdir -p "$MNT/boot/grub2" "$MNT/boot/efi/EFI/BOOT"
cat > "$MNT/etc/fstab" <<EOF
UUID=$ROOT_UUID /          xfs  defaults             0 0
UUID=$ESP_UUID  /boot/efi  vfat umask=0077,shortname=winnt 0 2
EOF

# grub2-install (BIOS) needs a live /dev + /proc inside the chroot.
mount --bind /dev  "$MNT/dev"
mount --bind /proc "$MNT/proc"
mount --bind /sys  "$MNT/sys"
chroot "$MNT" grub2-install --target=i386-pc --recheck "$LOOP" \
  || die "grub2-install failed"
[ -f "$MNT/boot/initramfs-$KVER.img" ] || \
  chroot "$MNT" dracut -f --kver "$KVER" || die "initramfs missing and dracut failed"

# BIOS grub.cfg — serial SOL (ttyS0) + VGA; UUID-rooted.
cat > "$MNT/boot/grub2/grub.cfg" <<EOF
serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1
terminal_input serial console
terminal_output serial console
set timeout=5
set default=0

menuentry 'COPS Appliance $VER (RHEL 9.8)' {
  linux16 /boot/vmlinuz-$KVER root=UUID=$ROOT_UUID ro \
      console=tty0 console=ttyS0,115200 crashkernel=auto net.ifnames=1
  initrd16 /boot/initramfs-$KVER.img
}
EOF
touch "$MNT/boot/grub2/grubenv"

# UEFI: RHEL forbids grub2-install for efi (unsigned builds unsupported) —
# the signed-chain packages ARE the mechanism.  shim (BOOTX64.EFI) at the
# fallback path loads grubx64.efi FROM THE SAME DIRECTORY, so grub + MokMan
# must sit beside it in EFI/BOOT — same layout as RHEL install media.
for f in grubx64.efi mmx64.efi; do
  [ -f "$MNT/boot/efi/EFI/BOOT/$f" ] || \
    cp -a "$MNT/boot/efi/EFI/redhat/$f" "$MNT/boot/efi/EFI/BOOT/$f" 2>/dev/null || true
done
[ -f "$MNT/boot/efi/EFI/BOOT/BOOTX64.EFI" ] || \
  cp -a "$MNT/boot/efi/EFI/redhat/shimx64.efi" "$MNT/boot/efi/EFI/BOOT/BOOTX64.EFI" 2>/dev/null || true
[ -f "$MNT/boot/efi/EFI/BOOT/grubx64.efi" ] \
  || say "  WARN: signed grubx64.efi absent — UEFI boot unavailable (BIOS only)"
cat > "$MNT/boot/efi/EFI/BOOT/grub.cfg" <<EOF
serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1
terminal_input serial console
terminal_output serial console
set timeout=5
set default=0

search --no-floppy --fs-uuid --set=root $ROOT_UUID

menuentry 'COPS Appliance $VER (RHEL 9.8)' {
  linux /boot/vmlinuz-$KVER root=UUID=$ROOT_UUID ro \
      console=tty0 console=ttyS0,115200 crashkernel=auto net.ifnames=1
  initrd /boot/initramfs-$KVER.img
}
EOF
# The redhat-dir grub (NVRAM-registered boots) reads ./grub.cfg too.
cp "$MNT/boot/efi/EFI/BOOT/grub.cfg" "$MNT/boot/efi/EFI/redhat/grub.cfg" 2>/dev/null || true

umount "$MNT/sys" "$MNT/proc" "$MNT/dev"
# Full-tree relabel on the real XFS — the earlier pass ran on the staging
# rootfs which cannot carry security.selinux when it lives on NFS.
chroot "$MNT" setfiles -q \
  /etc/selinux/targeted/contexts/files/file_contexts / 2>/dev/null || true
umount "$MNT/boot/efi" "$MNT"
losetup -d "$LOOP"; trap - EXIT

# -----------------------------------------------------------------------------
say "phase 12: compress + ship"
# -----------------------------------------------------------------------------
pigz -c "$RAW" > "$OUT_GZ.tmp" && mv "$OUT_GZ.tmp" "$OUT_GZ"
SHA="$(sha256sum "$OUT_GZ" | awk '{print $1}')"
echo "$SHA  $(basename "$OUT_GZ")" | tee "$OUT_GZ.sha256"
say "IMAGE READY: $OUT_GZ ($(stat -c%s "$OUT_GZ") bytes)"
say "sha256: $SHA"
