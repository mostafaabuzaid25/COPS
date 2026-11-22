#!/usr/bin/env bash
# Package installation is confined to a private mount/PID namespace + chroot.
set -euo pipefail
if [[ ${1-} != --inside ]]; then
  [[ $# == 1 && -d $1 && $1 != / ]] || { echo 'explicit prepared rootfs required' >&2; exit 2; }
  export COPS_BUILD_PARENT_MNT
  COPS_BUILD_PARENT_MNT=$(readlink /proc/self/ns/mnt)
  exec unshare --mount --pid --fork --kill-child --propagation private \
    bash "$0" --inside "$1"
fi
[[ $# == 2 && $(readlink /proc/self/ns/mnt) != "${COPS_BUILD_PARENT_MNT-}" ]] || { echo 'private mount namespace required' >&2; exit 2; }
root=$2
[[ -d $root/usr && -f $root/etc/debian_version && ! -L $root && $root != / ]] || exit 2
for directory in dev proc sys run etc usr; do
  [[ -d $root/$directory && ! -L $root/$directory ]] || { echo "unsafe rootfs directory" >&2; exit 2; }
done
mount --make-rprivate /
mkdir -p "$root/dev" "$root/proc" "$root/sys" "$root/run"
mount -t tmpfs -o mode=755,nosuid tmpfs "$root/dev"
mknod -m 666 "$root/dev/null" c 1 3
mknod -m 666 "$root/dev/zero" c 1 5
mknod -m 666 "$root/dev/random" c 1 8
mknod -m 666 "$root/dev/urandom" c 1 9
mkdir -p "$root/dev/pts" "$root/dev/shm"
mount -t devpts -o newinstance,ptmxmode=0666,mode=0620 devpts "$root/dev/pts"
ln -s pts/ptmx "$root/dev/ptmx"
mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs "$root/dev/shm"
mount -t proc -o nosuid,nodev,noexec proc "$root/proc"
mount -t tmpfs -o mode=755,nosuid,nodev tmpfs "$root/run"
# No host /dev tree, sysfs, sockets, credentials or application state is mounted.
chroot "$root" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root \
  DEBIAN_FRONTEND=noninteractive LC_ALL=C /bin/bash -euo pipefail <<'CHROOT'
apt-get -o APT::Get::AllowUnauthenticated=false -o Acquire::Retries=2 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 update
apt-get -o APT::Get::AllowUnauthenticated=false -o Acquire::Retries=2 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -y --no-install-recommends install \
  python3 \
  r-base-core r-cran-dbi r-cran-rsqlite r-cran-httpuv r-cran-jsonlite \
  r-cran-openssl r-cran-yaml r-cran-curl r-cran-processx r-cran-digest r-cran-sodium
Rscript --vanilla -e 'for (p in c("DBI","RSQLite","httpuv","jsonlite","openssl","yaml","curl","processx","digest","sodium")) stopifnot(requireNamespace(p, quietly=TRUE)); stopifnot(R.version$arch == "x86_64")'
getent group copsdata >/dev/null || groupadd --system copsdata
id copsdata >/dev/null 2>&1 || useradd --system --gid copsdata --home-dir /var/lib/cops-data --shell /usr/sbin/nologin copsdata
install -d -m 0750 -o copsdata -g copsdata /var/lib/cops-data /var/log/cops-data
install -d -m 0750 -o root -g copsdata /etc/cops-data
usermod --lock root
apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
# Template identity is not appliance identity; systemd creates it at first boot.
rm -f /etc/machine-id /var/lib/dbus/machine-id /etc/ssh/ssh_host_*
: > /etc/machine-id
CHROOT
# Mounts disappear with this namespace, even on failure; no host unmounts.
