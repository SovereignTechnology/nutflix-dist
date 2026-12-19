# Pinned public keys

Public key material only. Nothing secret ever goes in this directory.

| File | What | Set by |
|---|---|---|
| `stable.fpr` | primary fingerprint of git@sovtech.pro (40 upper-case hex, one line) | set 2026-12-07, key `10E7E96...FA487C5F` (ed25519, expires 2028-11-20 — rotate before then) |
| `stable.pgp` | that public key, binary (`gpg --export`), the same bytes alpha pins in `/etc/pkg-pull/keys/stable.pgp` and the packages ship as `/usr/share/keyrings/nutflix-archive-keyring.pgp` | set 2026-12-07 |
| `edge.fpr` | primary fingerprint of the edge-only key | when the edge key is minted (Phase 3) |
| `edge.pgp` | that public key, binary | same |

Until they exist, `distribute.sh`, `edge/sign-edge.sh` and the edge workflow refuse to run.
`edge.fpr` must never equal `stable.fpr`; `edge/sign-edge.sh` and alpha's puller both check it.
