# COPS Root CA — custody and ceremony runbook

> The root already exists and is the production trust anchor
> (`O=CWRU, CN=COPS Root CA`, `/var/lib/cops-pki/`). This runbook
> converts it to **offline custody** and uses it to sign the
> intermediate — it never mints a second root with this CN.

## Custody model

- Root private key lives on **encrypted offline media** (LUKS volume or
  `age`-encrypted file), in **two** copies held by two custodians.
- An air-gapped or network-isolated "ceremony host" performs signing.
  After each ceremony the key returns to offline custody and the
  ceremony host's copy is securely erased (`shred` / media re-encrypt).
- The online `/var/lib/cops-pki/private/` copy is **retired** after the
  intermediate ceremony proves the escrow works — that is the security
  change this project makes to the existing root.

## Ceremony 1 — escrow + intermediate issuance (one-time, pkiadm pair)

Run on the ceremony host as pkiadm, with a second admin witnessing.

```bash
# 0. Record ceremony metadata (date, attendees, root cert SHA-256).
openssl x509 -in root-ca.crt -noout -fingerprint -sha256 -serial -dates

# 1. Escrow the EXISTING root key: copy root-ca.key into the LUKS volume,
#    verify sha256 matches the online copy, then seal. Repeat for copy 2.
sha256sum root-ca.key                       # record in ceremony log
mount /dev/mapper/pki-escrow /mnt/escrow && cp -a root-ca.key root-ca.crt /mnt/escrow/ && umount /mnt/escrow

# 2. Generate intermediate key (RSA-3072) + CSR.
openssl genrsa -out intermediate-ca.key 3072 && chmod 0600 intermediate-ca.key
openssl req -new -key intermediate-ca.key -out intermediate-ca.csr \
  -config csr.cnf -subj "/O=CWRU/CN=COPS Infrastructure Issuing CA"

# 3. Sign under the root (5y target, pathlen 0, nameConstraints).
openssl x509 -req -in intermediate-ca.csr -CA root-ca.crt -CAkey root-ca.key \
  -CAcreateserial -days 1826 -sha256 \
  -extfile sign-intermediate.cnf -extensions v3_intermediate \
  -out intermediate-ca.crt

# 4. Verify + record fingerprint; escrow intermediate pair (B-int).
openssl verify -CAfile root-ca.crt intermediate-ca.crt
openssl x509 -in intermediate-ca.crt -noout -fingerprint -sha256 -text | tee ceremony-log.txt

# 5. Distribute intermediate-ca.{crt,key} to ca01/ca02 via the approved
#    secret path. Root key returns to escrow; ceremony host copy erased.
shred -u root-ca.key   # on the ceremony host, after escrow verification
```

`csr.cnf` / `sign-intermediate.cnf` in this directory are the exact
configs used — they contain no secrets.

## Ceremony 2 — intermediate reissue (~every 4.5y, or DR-7)

Same as above with the intermediate-renewal notes in
`docs/infrastructure/disaster-recovery.md` DR-7: prefer re-certification
with the **same public key** when safe (chain pinning by name+key keeps
working); new key requires nothing extra — the root signature is what
clients verify.

## Ceremony 3 — intermediate compromise (DR-8)

Issue a revocation/CRL if CRL distribution points are in use, mint a
**new-key** intermediate, and run the emergency re-issuance in
`security-model.md`.

## Recovery / rollover of the ROOT itself

- Root cert expiry is years out but finite: begin planning a new root
  ≥18 months before expiry; new root is distributed **additively**
  through `ca_trust` (old+new overlap) then old is retired
  (`trust-distribution.md` §Rotation).
- Lost escrow + lost online copy = new root + full re-enrollment —
  the reason for two custodians and quarterly escrow inventory.
- Compromised root = rebuild PKI + re-enroll all trust — the reason the
  key is never online.

## Never

- Copy `root-ca.key` to any CA node, LB, DB node, or app host.
- Commit any root/intermediate key to git (harness test
  `test-no-secrets.sh` greps for PEM blocks).
- Sign server leaves directly with the root (except the documented
  bootstrap set during bring-up — each recorded with serial+CN).
