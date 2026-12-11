# Agent VMM cryptography profile

Suites approved 2026-08-12 (release-artifact boundaries narrowed by RFC22, 2026-08-27). Wire vectors in Go and Elixir enforce encodings; this page keeps the trust boundaries.

## Final suite boundaries

| Use | Suite | Authority → consumer |
| --- | --- | --- |
| Device identity, managed authority, mesh and route capabilities | P-256 ECDSA/SHA-256, compressed SEC1 key, fixed 64-byte `r \|\| s`, low-S | Separately owned device, authority, and registry-receipt keys → Host and registry verifiers |
| PIN or QR pairing | RFC 9382 SPAKE2-P256, HKDF-SHA256, HMAC-SHA256 | Both peers hold the short secret; the shared curve never authorizes key reuse |
| Post-PAKE exchange | Directional ChaCha20-Poly1305 (transcript, direction, sequence AAD) | PAKE transcript keys; Iroh authenticates transport only, not the PIN peer |
| Connector and gateway | TLS 1.3 + 256-bit rotatable base64 bearer (SHA-256 digest) | Independently issued TLS identity and credential → gateway admission |
| Iroh transport | QUIC/TLS endpoint identity | Device-signed binding; reachability never grants authority |
| Server-bound Runner/Host downloads | SHA-256 from the descriptor in the same Server release | Mismatch leaves the install untouched |
| macOS packages | Apple code signing and notarization | `codesign --verify` alone is structural only; publisher identity only with an owner-approved pinned Team ID |
| Third-party artifacts | Offline publisher signature | Only when the signer is independent of Server and CI |

Signatures cover `agent-vmm/signature/v1\0 || message type || \0 || deterministic protobuf`; unknown fields, non-canonical encodings, invalid keys, and high-S fail closed.

## Host trust boundaries

- Agent VMM protects against other non-administrator local users only; processes under the Host UID (Cue Main, Runner, Host) and administrators are trusted.
- Keychain and Secure Enclave need a signed agent session with a profile; otherwise private files. An existing Keychain install fails rather than fall back to files.
- Workloads get gVisor sandboxes but share the Guest kernel and CPU/memory. `198.18.0.0/15` is allowed for transparent proxies, so Host network and proxy config are trusted. Transport or endpoint observations grant no workload authority.

## Cryptographic review and key custody

Independent review of the SPAKE2 implementation (or an audited replacement) is a GA requirement. Keys are separated by purpose (device, authority, registry, PAKE, Iroh, artifact). Future offline rotations are signed by the previous anchor. The Gateway callback credential stays separate from the client issuer.

## Gateway CA custody and renewal

Per environment, separate server and client issuers, each root directly signing leaves, with SOFTWARE RSA3072/SHA256 keys in Cloud KMS (Terraform in `gcp-infra`). `comma-release` signs via Go `crypto/x509` and Smallstep `cloudkms`. One signer identity per environment, OIDC-bound to the repository ID, main ref, environment, and certificate workflow; Pods get leaf keys and public roots only.
KMS stops key export, not malicious signing by a compromised authorized signer; an imported offline backup stays a valid signer until retired. Disabling a signer stops issuance but revokes nothing (no CRL consumed).
One GSM bundle version holds both leaves and trust; delivery to the three native TLS Secrets is non-transactional, so retry the same candidate and roll both consumers. Leaves last one year; the monthly staging workflow renews within 60 days. A root change is an explicit owner operation; the missing staging client signer needs replacement with a brief control interruption.

## Production checks

| GA item | Authority | Decision |
| --- | --- | --- |
| PAKE review or replacement | Independent cryptographic review | Security owner |
| Managed and registry signer separation | Purpose-separated HSM/KMS policy | Violation blocks GA |
| Rotation and recovery drills | Current and replacement credentials | Release operator |
| Guest vulnerability scan, SBOM | Advisories; observed packages | Reported, not blocking |
| Iroh key and relay metadata policy | Privacy and security owners | Logging and retention follow it |
| Real-device pairing and fault matrix | macOS and provisioned devices | Release owner |

## Comma installation recovery proof

The original User proves the Host root with purpose `agent-vmm/registration-recovery/1` against the Host identity digest saved at installation; the endpoint signs nothing else. The 120-second challenge (32-byte nonce, revision, Session, subject, scope) is newline-delimited: purpose, then base64url `audience`, `subject`, `session_id`, `controller_binding`, `environment_id`, `operation_id`, `registration_id`, `nonce`, then decimal revision and Unix expiry, final newline; signature fixed 64-byte `r || s`.
A Workspace owner alone cannot adopt another subject's installation. Root mismatch, revocation, or a stale challenge fails closed; consumption rechecks subject, owner, scope, revision, and nonce under the installation row lock. A lost response is resolved by an authenticated read, never by replaying a consumed challenge. Local disposal disables recovery for that registration.
