# Bundled lldpd 1.0.23 — provenance

Vendored into the `cops-agent` wheel (`cops_agent/vendor/lldpd/`) so fleet
nodes gain LLDP peer evidence (`___NET_LLDP___` in the collection payload)
without a working OS package manager on the nodes.

## Source

- `lldpd-1.0.23.tar.gz` — https://github.com/lldpd/lldpd/releases/tag/1.0.23
  (upstream release, published 2026-10-25)

## Build

Built on a RHEL 8.10 x86_64 host (glibc 2.28 — the oldest fleet ABI), no
-devel packages required:

```
./configure --with-embedded-libevent --without-libbsd --without-readline \
            --without-xml --without-seccomp --without-snmp \
            --with-privsep-user=daemon --with-privsep-group=daemon \
            --localstatedir=/var/lib/cops-agent/var --sysconfdir=/etc
make -j4
# lldpcli is relinked statically against liblldpctl so no .so ships:
gcc -o lldpcli src/client/lldpcli*.o src/lib/.libs/liblldpctl.a
strip --strip-unneeded lldpd lldpcli
```

Both binaries link `libc` only — no bundled `.so`, no external runtime
dependency beyond glibc >= 2.28. JSON output (`lldpcli show neighbors
-f json`) is upstream's vendored JSON writer, no jansson needed.

`--localstatedir=/var/lib/cops-agent/var` is load-bearing, not cosmetic:
`cops-agent.service` runs `ProtectSystem=strict`, so `/var/run` is
read-only in the agent's mount namespace.  A chroot/socket/pid compiled
under `/var/run` makes every agent-spawned daemon die at startup; the
state dir is the only writable runtime location the unit guarantees.

## Runtime contract

The agent (`cops_agent/lldpd_ensure.py`) stages the binaries into the agent
state dir at serve-start and spawns:

```
lldpd -r -L <staged>/lldpcli
```

- `-r` receive-only — the node never emits LLDP frames; it only listens.
  Sufficient for the F4 topology-evidence gate (node reports its switch
  peer). CDP/EDP/FDP/SONMP stay disabled regardless.
- `-L` points lldpd's startup-config exec at the staged client — without
  it the daemon stays paused and receives nothing.
- privsep runs under `daemon:daemon`, chroot
  `/var/lib/cops-agent/var/run/lldpd` (compiled; writable inside the
  hardened unit).
- A pre-existing system `lldpcli`/`lldpctl` with a working socket wins —
  the bundled daemon is never spawned over it.

## Rebuild

Bump the tarball above, re-run the same configure/make/relink/strip on a
glibc <= oldest-fleet build host, replace the binaries, update this file's
hashes:

- lldpd   sha256: 0525b6f764f88de338470a7607db37c6387372148465845a7c252655026e2b13
- lldpcli sha256: 47eeaf812484a4a3c07b0274c927c1c66206d2e556411cc6c9c6d4ae46c19d8a
