# Security

## Threat model

The primary hostile component is **ARTEX's own workload**: its dynamically created per-task
Docker containers run attack tooling and untrusted target-derived inputs. If a worker escapes
or misbehaves, it must not be able to:

- read Azure instance metadata (IMDS) and steal the VM's managed identity token
- reach the Azure host agent / WSDAT endpoint (`168.63.129.16`) for host-level credentials
- reach other tenants' data (not applicable — single tenant) or the operator's session

The isolation guarantees below hold for containers attached to Docker **bridge** networks —
which is every network ARTEX's worker and egress-proxy containers use. They do **not** cover a
compromised **panel or runner**: the runner holds `docker.sock` by design (upstream pins it to
`cap_drop: ALL` + `CHOWN` only), and anything with that socket can start a `--network host`
container that reaches IMDS as a host process, bypassing the bridge filters entirely. That path
is managed through the trust boundary documented under "Container isolation", not through
firewall rules.

Secondary concerns: internet exposure of the panel, brute-force against SSH, and secret
exfiltration from disk, backups, or CI.

## Exposure model

- **No inbound ARTEX port, ever.** Console binds `127.0.0.1:8787`; the recording proxy
  (8788) also stays loopback. No NSG rule for either exists (D-02).
- **The panel is authenticated at the application level.** Verified against upstream: first
  visit to `/setup` requires the one-time setup token printed at startup; after that the panel
  requires login. "No auth at the edge" (D-02) means no *network-edge* authentication — the
  app itself is not open. Anyone reaching `localhost:8787` through an open tunnel still needs
  panel credentials.
- **NSG ships closed to the internet:** the only inbound rule is the Azure platform fabric
  `168.63.129.0/24` (wire server / VM agent / run-command channel — Azure-owned, not
  internet-reachable, required for the deploy path; D-21). SSH (22) is opened on demand per
  operator IP by `allow-ip.ps1` and removed with `-Remove`.
- **App access is an SSH tunnel:** `ssh -L 8787:127.0.0.1:8787 artex@<vm-ip>` →
  `http://localhost:8787`. Encryption and authentication come from SSH; nothing else listens
  on a public interface.
- **Defence in depth on the VM:** ufw defaults to deny-inbound/allow-outbound behind the NSG;
  fail2ban jails sshd; unattended-upgrades keeps the OS current.

## VM hardening (cloud-init)

Applied idempotently at provision time (`infra/cloud-init.yml`):

1. `artex` user (sudo, no password); operator SSH public key injected; root SSH login disabled
2. SSH hardening: `PasswordAuthentication no`, `PermitRootLogin no`, `AllowUsers artex`,
   `MaxAuthTries 3`, agent/X11 forwarding disabled
3. Docker Engine + compose plugin + Azure CLI installed (az CLI needed for MI-authenticated
   blob uploads in `backup.sh`)
4. `unattended-upgrades`, `fail2ban`, `needrestart` non-interactive
5. Data disk formatted/mounted only if unformatted; fstab by UUID
6. IMDS isolation (below)
7. sysctl: `rp_filter=1`, SYN cookies, `log_martians`, ignore ICMP redirects / bogus broadcasts
8. ufw: default deny inbound, allow outbound, **and an explicit `ufw allow 22/tcp` applied
   before the deny default is enabled** — enabling default-deny without it cuts SSH at first
   boot (D-25c). **Plus `ufw allow from 168.63.129.0/24 to any`** so the host firewall mirrors
   the NSG's platform-fabric exception (D-21, D-26b) — ufw must not block what the NSG
   admits, or the VM-agent/run-command channel dies at the host layer. Also
   `DEFAULT_FORWARD_POLICY=ACCEPT` in `/etc/default/ufw` so Docker bridge egress works; IMDS
   isolation is enforced by the `DOCKER-USER` drops, not by the FORWARD policy (D-26f)
9. Docker log caps: ARTEX's compose sets `json-file` 10m × 3 via a shared logging anchor
   (verified against upstream `docker-compose.yml`, release 0.7.2); a daemon-wide default in
   `/etc/docker/daemon.json` is installed as a backstop in case a future compose file drops it
10. **Docker IPv6 disabled** (`{"ipv6": false, "ip6tables": true}` in `daemon.json`): the IMDS
    isolation rules are IPv4-only, so IPv6 must have no path of its own — this keeps the
    isolation story single-protocol
11. **IMDS rules survive reboot:** cloud-init runs once at first boot, and Docker rewrites its
    own chains on daemon restart, so the drops are also installed as a `systemd` oneshot unit
    (`artex-imds-isolation`) that re-asserts them on every boot (idempotent). `deploy.sh` verifies the drops are present
    on every run and fails loudly if not — Bicep re-apply does **not** re-run cloud-init, so
    this unit is the only durable mechanism.

## Container isolation and IMDS (critical)

**Rule:** Docker bridge subnets are dropped from `FORWARD` and `DOCKER-USER` chains toward
`169.254.169.254` (IMDS) and `168.63.129.16` (Azure host agent / WSDAT). The drops are scoped
to **bridge sources only** — host-originated traffic to those endpoints (the VM agent,
`backup.sh`, bootstrap) must keep working (D-21). They are installed in `DOCKER-USER`, which
Docker never rewrites, and re-asserted at every boot by the `artex-imds-isolation` unit so they
survive `systemctl restart docker` (D-17). Ubuntu 24.04 uses the **iptables-nft** backend; the
unit must not assume legacy iptables.

- Worker containers and egress proxies therefore **cannot** read the VM's managed identity
  token or host credentials, even if fully compromised — **provided they stay on bridge
  networks**, which is all ARTEX puts them on.
- The VM's **own** MI access (host processes: `backup.sh`, bootstrap) is unaffected — those
  connections originate from the host, not the bridge.
- **Verified post-boot** (RUNBOOK.md): a throwaway container curls both endpoints and must
  time out. If it succeeds, the deployment is not safe to use.

Isolation layers, in order:

| Layer | Mechanism |
|---|---|
| ARTEX-native (first line) | ephemeral per-task worker containers; Landlock FS policy in `enforce` mode; no-new-privileges; egress proxy that **denies by default** and already blocks `169.254.169.254`, `168.63.129.16`, RFC1918, loopback and link-local at the proxy layer (verified against upstream `docs/SANDBOX.md`); workers never connect directly; `docker.sock` held only by the runner |
| Host (this repo) | IMDS/host-agent iptables drops for bridge traffic — defence-in-depth beneath the proxy; closed NSG; SSH-key-only; fail2ban; ufw |
| Identity | VM MI token reachable only from host processes and bridge-attached containers that the iptables drops block; see the trust boundary below for the one exception |
| Files | `.env` 0600 owned by `artex`; data dirs permissioned; secrets never in the repo, never in CI, never in logs. **Backup blobs are the documented exception** — they carry `keys/` and the `pg_dump` by necessity (see the trust-boundary note below and the accepted-risk register) |

### Trust boundary — what the firewall does not cover

The ARTEX runner holds `/var/run/docker.sock` by design (upstream runs it `cap_drop: ALL` +
`CHOWN` only, and refuses to mount the `keys/` dir into it). **Anything with that socket is
host root**: it can start a `--network host` container, which reaches IMDS as a host process
and bypasses the bridge drops entirely. The iptables rules cannot fix this — it is an
architectural property of ARTEX, not a deployment flaw.

Consequences, stated plainly:

- A compromised **worker container** is contained: bridge-only, egress-proxied, Landlock-confined, IMDS-blocked.
- A compromised **panel or runner** is host root **and** MI theft, full stop. Those two
  components are the trusted core of the system.
- Protection of the trusted core is therefore operational, not network-level: loopback-only
  panel bind, SSH-key-only access, ship-closed NSG, fail2ban, app-level panel auth, and
  keeping ARTEX current at a pinned, verified tag.

The post-boot IMDS test (RUNBOOK.md §1.4) exercises the **worker-escape** path only. It proves
bridge isolation works; it does not and cannot test the `docker.sock` path.

## Secret handling

| Secret | Where it lives | How it moves |
|---|---|---|
| `artex-pg-password`, `artex-runner-token`, `artex-secret-key` | Azure Key Vault (RBAC, purge protection, 90-day soft delete) | Generated once by `setup-secrets.ps1`, printed **once** to the operator's password manager, read by the VM MI at bootstrap |
| Foundry account key (`artex-foundry-key`) | Azure Key Vault | Fetched once by `setup-secrets.ps1` (`az cognitiveservices account keys list` → 0600 temp file → KV); read by the VM MI at bootstrap; never in repo/CI/Bicep |
| `/srv/artex/.env` | VM data disk, 0600, `artex` user | Materialised from KV at bootstrap; re-derivable, safe to delete; **not** included in backups |
| `keys/jwt.key`, `keys/secret.key` | VM data disk (`/srv/artex/keys/`) | Generated by ARTEX on first run; **losing them loses all DB-encrypted secrets**; included in nightly backup tar |
| LLM API keys | Azure AI Foundry account key in KV → `.env`, or added/rotated in the ARTEX UI (encrypted in Postgres) | Materialised at bootstrap or via the UI; never in this repo |
| SSH key | Private key: operator's machine / password manager only. Public key: deploy-time Bicep parameter — `$env:ARTEX_SSH_PUBKEY`/prompt (there is no CI path that handles it — D-33) | Private key never leaves the operator; public key never committed |

Invariants:

- **Nothing sensitive is ever committed:** the git repo, `main.bicepparam`, CI logs, and
  workflow files contain no secrets, no SSH public key, and no Azure identifiers.
  **Backup blobs are the documented exception** — they necessarily contain `keys/` and the
  database dump (see accepted risks and D-24); `.env` is not among them.
- **No SAS token exists anywhere.** Blob uploads use the VM's managed identity.
- **There is no CI deployment path, and CI holds no Azure credentials at all (D-33).** The
  only workflow with write access (`publish-template.yml`) compiles Bicep offline, commits
  the generated `infra/main.json` back to the repo, and publishes a release asset with
  `contents: write` — no repo secrets, no OIDC, no subscription access. There
  are therefore no `AZURE_CLIENT_ID` / `AZURE_TENANT_ID` / `AZURE_SUBSCRIPTION_ID` /
  `ARTEX_SSH_PUBKEY` GitHub repo secrets to protect, because none exist.
- **KV values are never regenerated** by any script; `setup-secrets.ps1` is idempotent.
- **Secret generation and transport:** values come from a cryptographically secure RNG
  (`[System.Security.Cryptography.RandomNumberGenerator]`, ≥ 256 bits) — never `Get-Random`.
  `artex-secret-key` is stored as 64-char lowercase hex; the app's decoder rejects
  unpadded base64url (D-38).
  Secret values are never passed as command-line arguments (visible in process lists and in
  `~/.azure` command history): they go through a 0600 temp file (`az keyvault secret set
  --file`) or stdin, deleted immediately after use.

## Accepted risks

| Risk | Detail | Mitigation / why accepted |
|---|---|---|
| Key Vault dependency | Bootstrap and secret rotation need KV reachable and intact; **KV loss = secret loss** | Purge protection + 90-day soft delete (Bicep); mandatory password-manager copy of all three secrets at setup (RUNBOOK.md) |
| Backup scope | Logical only (dump + keys + data tar), 14-day window, LRS single-region blob; no disk snapshots, no Azure Backup vault | ~$0 cost and simplicity vs faster full-disk RTO consciously traded (D-08); restore procedure tested occasionally per RUNBOOK.md |
| Outbound scanning from Azure | ARTEX workers emit real pentest traffic from an Azure IP; expect target rate-limits, abuse reports, possibly Azure-side reports | Out of scope to solve; documented for the operator |
| Dynamic IPs | Operator IP moves break NSG rules (re-run `allow-ip.ps1`); the VM's public IP changes only if the PIP resource is deleted (full re-provision) — Standard SKU is static and retained across stop/start (D-35) | Documented; both are one-command fixes |
| Leftover SSH rule | Forgetting `-Remove` leaves a temp rule | Key-only auth + fail2ban contain it; rules swept on next script run |
| Backup blob contents | Blobs contain `keys/` (incl. `jwt.key`, `secret.key`) **and the full `pg_dump`** — the database and its keys travel together; `.env` is not included | Unavoidable: the dump without `keys/` is unrecoverable, so restorability requires the keys. Blobs are access-controlled via MI only (no public access, no shared keys); the MI role has **no delete** (D-16); 14-day lifecycle expiry. Recorded in D-24 |
| `docker.sock` trust boundary | A compromised panel or runner is host root and can reach IMDS via a host-network container; the bridge iptables drops do not cover it | Architectural property of ARTEX (runner must hold the socket); mitigated operationally — loopback bind, SSH-key-only, closed NSG, app-level auth, pinned verified tags. See "Trust boundary" above |
| Silent backup failure | `backup.sh` failures surface only via a marker file and empty staging dir — detected only when someone SSHes in and looks | No alerting service is in scope (hard constraint). Accepted: check `backup.failed` during any SSH session; restore procedure is exercised occasionally per RUNBOOK.md |
| Key Vault / Foundry internet-reachability | Neither has a private endpoint or VNet service endpoint (not in scope); both are reachable over the public internet | Key Vault: RBAC + purge protection + 90-day soft delete; Foundry: account key auth + network ACLs defaulting to allow (AzureServices bypass). Accepted; private endpoints are a documented future hardening (D-24) |
| Backups are not crash-consistent | `pg_dump` is online but the `data/` tar is not point-in-time-aligned with it; a restore may miss writes between dump and tar | Logical-backup design choice (D-08); for a single-operator research workload, seconds of skew are acceptable. Accepted (D-24) |
| Foundry account-key blast radius | The CognitiveServices account key is an **admin** key (control plane + data plane). A compromised VM — the documented `docker.sock` boundary — could renew keys, create deployments (cost), and read project data | ARTEX cannot refresh Entra tokens, so key auth is required (D-20) — and managed identity cannot substitute, because ARTEX has no Azure SDK and the MI-to-Bearer workaround would require punching an IMDS hole through D-14 (D-34). Mitigations: deployment TPM rate limit (D-27), task budgets, closed NSG. Upgrade path: manually-created Foundry **scoped key** (expiry + model restriction) stored in KV. Accepted for now (D-24) |