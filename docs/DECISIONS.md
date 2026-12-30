# Decision Log

Decisions made 2026-12-30 during planning. Each entry: what was decided, why, and what was
rejected. Supersede by adding a new entry — do not rewrite history.

## D-01 — App from prebuilt GHCR images, tag pinned

**Decision:** Deploy `ghcr.io/baarai/artex:<tag>` using ARTEX's official
`docker-compose.ghcr.yml` overlay. The tag is pinned per deploy and bumped deliberately.

**Why:** Fast and reproducible deploys; no toolchain build on the VM; the image is the same
artifact ARTEX publishes and tests.

**Rejected:** Building from source on the VM (slow, needs build tooling, non-reproducible).

## D-02 — No inbound ARTEX port, ever; access via SSH tunnel

**Decision:** The ARTEX console binds `127.0.0.1:8787` on the VM. There is no NSG rule for
8787 or 8788, now or later. Access is
`ssh -L 8787:127.0.0.1:8787 artex@<vm-ip>` → browse `http://localhost:8787`.

**Why:** ARTEX is a powerful, unauthenticated-at-the-edge control panel for autonomous
attack tooling. The smallest attack surface is no attack surface. SSH transport provides
encryption and authentication; a second web-facing listener would add certificate and proxy
complexity for zero benefit.

**Rejected:** (a) plain HTTP with a public IP + password; (b) Let's Encrypt + Caddy reverse
proxy; (c) self-signed TLS. All add moving parts and exposure without meaningful gain for a
single-operator tool.

## D-03 — No HTTPS / reverse proxy / DNS

Consequence of D-02: the SSH tunnel is the only transport. No certificates, no DNS record,
no Caddy/Traefik.

## D-04 — NSG ships closed; SSH opened on demand

**Decision:** The NSG has **zero inbound rules** at provision time.
`scripts/allow-ip.ps1` detects the operator's current public IP and creates a temporary rule
allowing TCP 22 from it; `-Remove` deletes it; stale temporary rules are swept on the next run.

**Why:** The VM is unreachable from the internet by default. Access is granted per session to
a known IP, and the only service reachable is SSH with key-only auth.

**Rejected:** A permanently open SSH rule from anywhere (brute-force surface); Bastion
(excluded by constraint — extra service, extra cost, extra identity path); a fixed allow-list
(operator IPs change).

**Known limitation:** Azure NSG rules do not expire natively. "Expiry" is lazy — rules are
tagged with creation time and swept on the next `allow-ip.ps1` run. True auto-expiry would
need Logic Apps/Automation, deliberately excluded for simplicity. Forgetting `-Remove`
leaves a rule; key-only auth + fail2ban contain it.

## D-05 — Dynamic public IP

**Decision:** No static public IP. The VM's IP may change on rebuild/stop-start.

**Why:** Saves ~$3–5/month; the IP is only used as an SSH destination and is re-discoverable
from Azure at any time. If it changes, re-run `allow-ip.ps1` and update the SSH target.

## D-06 — Region and naming

**Decision:** Region configurable in `infra/main.bicepparam`, default `swedencentral`.
Name prefix configurable. All resources derive names from the prefix.

**Superseded in part by D-28:** the three globally-scoped names (storage, Key Vault, Foundry)
now also derive from a configurable `resourceSuffix`, not just the prefix. Region-local names
(VNet, subnet, NSG) are unchanged.

The SSH public key is **not** part of `main.bicepparam` or any committed file: it is a
deploy-time Bicep parameter — `$env:ARTEX_SSH_PUBKEY` or an interactive prompt locally; a
GitHub repo secret in CI, passed to Bicep as `sshPublicKey`.

## D-07 — Disk encryption: platform-managed only

**Decision:** Azure platform-managed at-rest encryption (default, free). No customer-managed
keys, no Key Vault keys for disks.

**Why:** Meets at-rest encryption requirements without key-management ceremony on a
single-tenant dev/test-adjacent workload.

**Rejected:** CMK via Key Vault key (added complexity, key-availability coupling, no
compliance requirement driving it).

## D-08 — Nightly blob backups via managed identity

**Decision:** `backup.sh` on the VM runs nightly: `pg_dump -Fc` + tar of `data/` and `keys/`,
uploaded to the `artex-backups` blob container **using the VM's managed identity** (no SAS
token anywhere), verified, then rotated after 14 days (script + container lifecycle policy).

**Why:** ~$0.10–1/month. Simple, inspectable, restorable without Azure Backup machinery.
Managed identity removes the long-lived-credential problem that SAS tokens create.

**Rejected:** (a) Disk snapshots: ~$25–50/month at this size, and snapshot-restore couples
backup to disk geometry; (b) Azure Backup vault: ~$19/month plus vault/Policy complexity;
(c) SAS-based upload: long-lived credential, rotation burden, broader blast radius.

**Conscious trade:** logical-only backup (no full-disk disaster snapshot), 14-day window,
LRS single-region blob. Accepted in SECURITY.md.

## D-09 — Data disk: 256 GB Premium SSD, growable

**Decision:** 256 GB `Premium_LRS` data disk mounted at `/srv/artex`. Growable online with
`az disk update --size-gb` + `growpart` + `resize2fs` (procedure in RUNBOOK.md).

## D-10 — GitHub Actions optional, manual dispatch only

**Decision:** Workflows are optional and exist only where they add value;
`workflow_dispatch` only (no push-triggered deploys). Every workflow action has a local `az` CLI equivalent
(`deploy-azure.ps1`, `az vm run-command`).

**Why:** The local path must be proven and complete first; CI is a convenience, not a
dependency. Manual dispatch prevents accidental deploys. CI inputs are GitHub repo
**secrets** (`AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`,
`ARTEX_SSH_PUBKEY`), never committed; OIDC means no client secret exists.

## D-11 — VM system-assigned managed identity

**Decision:** The VM gets a system-assigned managed identity. It is granted *Key Vault
Secrets User* (read app secrets at bootstrap) and *Storage Blob Data Contributor* (upload
backups). No SAS tokens, no stored credentials, no client secrets in CI.

**Why:** Removes every long-lived secret from the system except the Key Vault values
themselves. Container isolation rules (SECURITY.md) guarantee containers can never obtain the
MI token — only host processes can.

## D-12 — VM size and image

**Decision:** `Standard_D4s_v5` (4 vCPU / 16 GB), Ubuntu 24.04 LTS gen2, publisher version
pinned as a Bicep parameter.

## D-13 — Operator scripts PowerShell; VM scripts bash

**Decision:** All operator-side scripts (`deploy-azure.ps1`, `setup-secrets.ps1`,
`allow-ip.ps1`, `setup-github.ps1`) are PowerShell — pwsh runs on Windows, Linux and macOS.
On-VM scripts (`bootstrap.sh`, `deploy.sh`, `backup.sh`) are bash, uploaded over SSH (scp)
from the operator's PowerShell; bootstrap installs `deploy.sh`/`backup.sh` into
`/srv/artex/` and sets up the nightly cron.

**Superseded in part by D-19a and D-26c:** scripts are now streamed over SSH stdin — never
scp'd — and the whole `scripts/` tree is streamed as a tarball; bootstrap installs from it.

**Superseded in part by D-33:** `setup-github.ps1` is listed above as an operator script but
was never built and will not be — there is no CI deployment layer. The PowerShell-for-
operators rule stands for every script that does exist.

**Why:** The operator works cross-platform in PowerShell; the VM is Linux-only by design, so
its scripts need no cross-platform layer.

## D-14 — Standalone repo; ARTEX fetched from upstream at deploy time

**Decision:** This repo contains deployment artefacts only. ARTEX code is cloned onto the VM
from `https://github.com/BaaRai/ARTEX` at the pinned tag during bootstrap; nothing is
vendored, and no dependency exists on any other folder, checkout, or parent repository.

**Why:** The repo can be cloned anywhere and works with zero external context. Upstream
remains the single source of ARTEX code and compose files.

## D-15 — Key Vault as source of truth for ARTEX secrets

**Decision:** A Key Vault (Standard, RBAC authorization, purge protection, 90-day soft
delete) holds `artex-pg-password`, `artex-runner-token`, `artex-secret-key`.
`scripts/setup-secrets.ps1` generates them once (never regenerates) and prints them once for
the operator's password manager. The VM materialises `/srv/artex/.env` from KV at bootstrap.

ARTEX's own `keys/jwt.key` and `keys/secret.key` remain files on the data disk (ARTEX expects
them there); they are covered by the nightly backup tar.

**Why:** Secrets outlive the VM, are auditable, and never touch the repo, GitHub, CI logs, or
backup blobs. The `.env` on disk is a derived, re-derivable artefact.

**Conscious trade:** KV loss = secret loss. Mitigations: purge protection + soft delete, and
the mandatory password-manager copy at setup time. Accepted in SECURITY.md.

## D-16 — Storage hardening and a no-delete backup role (supersedes parts of D-08/D-11)

**Decision:** The storage account is created with `allowBlobPublicAccess: false`,
`minimumTlsVersion: TLS1_2`, and `allowSharedKeyAccess: false` (managed identity only). The VM
MI is granted a **custom "Storage Backup Writer" role** — upload/read/list on the backup
container, **no delete** — instead of *Storage Blob Data Contributor*. Backup expiry is
therefore exclusively the container lifecycle policy's job (14 days); `backup.sh` no longer
deletes blobs and no longer needs a "rotation suspends on failure" mechanism.

**Why:** Defense against a compromised VM: with Blob Data Contributor, an attacker holding
the MI could delete the backups — including the only copy of `keys/`. A no-delete role makes
backup destruction impossible without operator action. Shared-key access off removes an
entire credential class. The lifecycle policy already existed as a backstop; it becomes the
primary mechanism.

**Rejected:** Keeping Blob Data Contributor for script-side rotation (rotation complexity
and a delete permission that buys nothing the lifecycle policy doesn't provide).

## D-17 — IMDS isolation must survive reboot; Docker IPv6 disabled

**Decision:** The iptables drops for `169.254.169.254` / `168.63.129.16` are installed by
cloud-init **and** by a `systemd` oneshot unit (`artex-imds-isolation`) that re-asserts them
on every boot. `deploy.sh` verifies the drops on every run and fails loudly if missing.
Docker is configured `ipv6: false` + `ip6tables: true` in `daemon.json`, so the IPv4-only
drops have no IPv6 path around them. A daemon-wide `json-file` log cap (10m × 3, matching
ARTEX's compose anchor — verified against upstream 0.7.2) is installed as a backstop.

**Why:** Cloud-init runs once at first boot; Bicep re-apply does not re-run it; Docker
rewrites its own chains on restart. Without the boot unit, a reboot could silently remove the
last line of defence against MI theft. IPv6 would be a second, unfiltered path to the same
endpoints.

## D-18 — Trust boundary documented: runner/panel are trusted; panel auth verified

**Decision:** SECURITY.md states plainly that the isolation guarantees cover **bridge-attached
containers only**. The ARTEX runner holds `docker.sock` by design (upstream: `cap_drop: ALL` +
`CHOWN`), and anything with that socket can start a host-network container that reaches IMDS
regardless of the firewall — so a compromised panel or runner is host root + MI theft. That
path is managed operationally (loopback bind, SSH-key-only, closed NSG, app-level auth,
pinned verified tags), not by firewall rules. The post-boot IMDS test is documented as
covering worker-escape only. Separately, verified against upstream: the panel **is**
authenticated at the application level (one-time `/setup` token, then login) — D-02's "un
authenticated at the edge" refers to the network edge only.

**Why:** The previous docs implied containers "can never" obtain the MI token. That is false
for the socket-holder path, and an overstated guarantee is worse than an accurate one: the
operator would trust a test (the bridge curl check) that cannot see the real risk.

## D-19 — Operator and CI hygiene hardening

**Decision:** (a) VM scripts are streamed to the VM over SSH stdin (`ssh … "sudo bash -s" <
script`), never scp'd to world-writable `/tmp`. (b) `setup-secrets.ps1` generates values with
`RandomNumberGenerator` (≥ 256 bits) and never passes secret values as CLI arguments — they
go through a 0600 temp file or stdin, deleted immediately. (c) CI least privilege: the OIDC
identity's role is scoped to the resource group by default; federated credential is
repo+environment-scoped; all workflow actions pinned to commit SHAs; minimal `permissions:`
blocks. (d) `allow-ip.ps1` writes `/32` sources and prints the full list of open `tmp-ssh-*`
rules at the end of every run. (e) SSH hardening adds `AllowUsers artex`, `MaxAuthTries 3`,
agent/X11 forwarding off. (f) The RUNBOOK's IMDS test image is pinned by digest.

**Why:** Each item closes a small but real exposure (script swap in `/tmp`, secrets in
process lists/history, over-broad CI role, invisible leftover NSG rules, brute-force surface,
floating test image) at near-zero cost.

**Superseded in part by D-26c:** the stream form is now a **tarball of the whole `scripts/`
tree** over SSH stdin (the `sudo bash -s < script` example above is historical); bootstrap
runs from the extracted tree at `/srv/artex/src/`.

## D-20 — Azure AI Foundry as the LLM provider

**Decision:** The deployment provisions an **Azure AI Foundry** hub
(`Microsoft.CognitiveServices/accounts`, kind `AIServices`), a project, and a named model
deployment — all declaratively in Bicep, tagged like every other resource. ARTEX has **no
native Azure provider** (verified against upstream 0.7.2 `agent/provider.go`: providers are
`anthropic | openai | openai-responses | ollama | bedrock-gateway`), so it consumes Foundry's
**OpenAI-compatible endpoint** (`https://<account>.services.ai.azure.com/openai/v1`, Bearer
key, no `api-version` param) through four env vars materialised into `/srv/artex/.env` from
Key Vault at bootstrap:

| Env var | Value | Source |
|---|---|---|
| `ARTEX_LLM_PROVIDER` | `openai` | fixed |
| `OPENAI_API_KEY` | Foundry account key | KV `artex-foundry-key` |
| `ARTEX_LLM_BASE_URL` | `https://<account>.services.ai.azure.com/openai/v1` | KV `artex-foundry-endpoint` |
| `ARTEX_LLM_MODEL` | the deployment name | KV `artex-foundry-model` |

The account key is fetched **once** by `setup-secrets.ps1` via `az cognitiveservices account
keys list` and stored in KV; endpoint and model name are also stored in KV so `bootstrap.sh`
needs no extra arguments. No secret value lives in Bicep, `main.bicepparam`, or CI.

The Bicep-declared **project** (`artex`) is a Foundry UI workspace only: the model deployment
is **account-level**, and ARTEX consumes the **account** endpoint (`/openai/v1`). No
project-scoped endpoint is used anywhere.

**Defaults:** model `gpt-4.1` @ version `2025-04-14`, SKU `GlobalStandard`, capacity `1`
(raise for higher throughput). Model availability is **region-dependent** — the operator
verifies the model exists in the target region before apply
(`az cognitiveservices model list --location <region> -o table`).

**Superseded by D-27:** model `gpt-6-luna` @ `2026-09-22` (format `OpenAI`), SKU
`DataZoneStandard`, capacity `50` = 50k TPM. D-20's mechanism (endpoint, env vars, KV wiring)
is unchanged.

**Why:** Foundry is Azure-managed and (for Azure OpenAI/Foundry) does not train on customer
data. Its OpenAI-compatible surface lets ARTEX run **unmodified** — no fork, no proxy shim.
Keeping the key in KV preserves the "no secrets in repo/CI/Bicep" invariant (D-15).

**Rejected:** (a) a translation proxy to another provider — unnecessary, the compatible
endpoint works directly; (b) Entra ID / managed-identity auth for the LLM call — ARTEX sends a
static Bearer token and cannot refresh, so key auth is required; (c) configuring the LLM only
in the ARTEX UI (encrypted in Postgres) — more secure at rest but manual per environment; kept
as a documented later hardening option, not the first-run path.

**Conscious trade:** the CognitiveServices account key is an **admin** key (control plane +
data plane). A compromised VM — the documented `docker.sock` trust boundary — could renew keys,
create deployments (cost), and read project data. Accepted for now; the documented upgrade path
is a Foundry **scoped key** (expiry + model restriction) created manually and stored by
`setup-secrets.ps1`. Token cost is bounded by the deployment's capacity (TPM — a *rate*
bound, not a spend ceiling; corrected by D-27(d)) and ARTEX's own task budgets.

## D-21 — NSG "ship closed" exception: Azure fabric + VNet

**Decision:** D-04's "zero inbound rules" is amended to "closed except one exception." The NSG
carries a single inbound allow rule for the **Azure platform fabric** `168.63.129.0/24` (wire
server `168.63.129.16`, VM agent, extensions, `az vm run-command`). The VM is placed in a
dedicated VNet (`10.0.0.0/16`) / subnet (`10.0.0.0/24`) with this NSG attached. The IMDS /
host-agent iptables drops are scoped to **Docker bridge sources in the `DOCKER-USER` chain** so
they block container traffic without killing the host's own agent connection.

**Why:** Without the fabric exception the VM agent breaks and `az vm run-command` — the
inbound-free deploy path the whole model depends on — fails. The range is Azure-owned and not
internet-reachable, so the exception adds no user-facing attack surface. Scoping the IMDS drops
to bridge sources (rather than all traffic) keeps host MI access working.

**Supersedes:** the "zero inbound rules" wording of D-04. The on-demand SSH rule mechanism
(`allow-ip.ps1`) is unchanged.

## D-22 — Supply-chain pinning and tag naming

**Decision:** (a) `deploy.sh` / `deploy.yml` pin the ARTEX checkout to a **commit SHA** and the
GHCR images to **digests**, not mutable tags. (b) Upstream git tags carry a leading `v`
(verified: latest tag `v0.7.2`, commit `1418228`), so the `-Tag` default is **`v0.7.2`**, not
`0.7.2`. (c) The RUNBOOK IMDS test image stays pinned by digest (extends D-19f).

**Why:** Mutable tags are a supply-chain risk — a tag can be silently moved. SHAs and digests
are immutable. The `v` prefix is a factual correction verified against upstream; deploying with
`-Tag 0.7.2` would fail to resolve.

**Mechanism (D-26a):** `scripts/pins.txt` maps each deployed GHCR image+tag to its digest;
`deploy.sh` pulls **by digest** and refuses to deploy an unpinned tag.

**Superseded in part by D-33:** the digest-pinning rule is unchanged, but `deploy.yml` no
longer exists and never did — the version pin lives in `bootstrap.sh`/`deploy.sh` and
`scripts/pins.txt` only. Nothing here is weakened; one of the two places it named is gone.

## D-23 — CI `production` environment with required reviewers

**Decision:** The optional GitHub workflows run in a **`production` GitHub environment
configured with required reviewers**. A `workflow_dispatch` alone is not enough to run a deploy:
a human must approve. This gates the `az vm run-command` path, which can reach root on the VM
and read the three KV secrets via the VM's managed identity.

**Why:** Without an approval gate, a compromised `workflow_dispatch` (or anyone with repo write)
could invoke run-command → root → exfiltrate the KV secrets. Required reviewers make CI a
human-approved path, consistent with the "manual-only, local-first" intent (D-10).

## D-24 — Accepted-risk register expansion

**Decision:** SECURITY.md's accepted-risks table is expanded to record four previously-implied
gaps honestly: (a) **backup blobs contain `keys/` (`jwt.key`, `secret.key`) and the `pg_dump`** —
the earlier "secrets never in backups" claim is corrected to "the app keys are in backups by
necessity (the dump is unrecoverable without them); `.env` is not"; (b) **Key Vault and the
Foundry account are internet-reachable** (no private endpoint / VNet service endpoint in scope) —
guarded by RBAC + purge protection + network ACLs, not network isolation; (c) **backups are
logical and not crash-consistent** — `pg_dump` is online but the `data/` tar is not
point-in-time-aligned with it; (d) the **Foundry account-key blast radius** (see D-20).

**Why:** An overstated or incomplete risk posture is worse than an accurate one. Recording these
gives the operator a real checklist and sets correct expectations for restore and compromise.

## D-25 — Runbook and hardening corrections

**Decision:** Fold these correctness fixes into the docs: (a) **RUNBOOK §2.4 restore:**
`pg_restore` must read the dump from **stdin** (`docker compose exec -T postgres pg_restore … <
/path`), not a container-resident path (the container cannot see host `/tmp`); stage the dump at
`/srv/artex/backups/restore/` with `0600`, not world-readable `/tmp`. (b) **RUNBOOK §2.6
rotation:** set secret values via `az keyvault secret set --file` (0600 temp) or stdin — never
`--value` (leaks into shell history and the process list). (c) **ufw must explicitly `allow
22/tcp`** before enabling default-deny inbound, or first-boot SSH is cut. (d) The VM image
reference is publisher `Canonical` / offer `0001-com-ubuntu-server-noble` / sku `24_04-lts-gen2`
(**D-32 corrects the offer and sku** — that pair does not exist in the Marketplace catalog; the
`allowExtensionOperations` point in this entry is unaffected);
`allowExtensionOperations` is an **image feature, not a VM property**, so it is removed from the
VM spec. (e) The repo grep audit (AGENTS.md → Verification) **whitelists `DECISIONS.md`** so the legitimate
historical "Blob Data Contributor" references in D-08/D-11 are not false-flagged (D-16 supersedes
them).

**Why:** These are correctness bugs that would bite during a real restore, secret rotation, or
first boot. Fixing them in the docs before implementation keeps the docs as a true contract.

## D-26 — Review round 2: pinning mechanism, firewall consistency, script provenance, restore completeness

**Decision:** Fold these fixes into the docs (second review pass, 2026-12-30):

(a) **Digest-pinning mechanism specified (completes D-22a).** `scripts/pins.txt` lists every
GHCR image ARTEX deploys as `image@tag sha256:<digest>`, resolved with
`docker buildx imagetools inspect <image>:<tag>` and **reviewed/committed when the pin is set**.
`deploy.sh` pulls **by digest** (immutable), re-tags locally to the requested tag so the
compose files resolve, and **refuses to deploy a tag with no pin entry** (fail loudly).
Images upstream already digest-pins (e.g. `postgres:16-alpine@sha256:…` in
`docker-compose.yml`) need no entry. Bumping ARTEX = resolve the new digest → update
`pins.txt` + the `-Tag` defaults → commit → deploy.

(b) **ufw mirrors the NSG fabric exception.** cloud-init adds `ufw allow from
168.63.129.0/24 to any` alongside `ufw allow 22/tcp`: the host firewall must not contradict
the D-21 NSG exception (otherwise ufw can block the very VM-agent/run-command channel the
NSG admits). The range is Azure-owned platform space, not internet-reachable, so the rule
adds no user-facing surface. RUNBOOK §1.4 verifies the run-command channel end-to-end at
first boot; if fabric traffic proves outbound-only, the rule is harmless and stays.

(c) **`deploy.sh` has one source of truth.** The repo's `scripts/` tree is streamed to the VM
as a **tarball over SSH stdin** (never scp'd — D-19a); `bootstrap.sh` installs
`deploy.sh`/`backup.sh` from the streamed tree (`/srv/artex/src/`) into `/srv/artex/`,
**refreshing the installed copies on every run**. Day-to-day updates and `az vm run-command`
invoke the **installed** `/srv/artex/deploy.sh` — never a streamed repo copy. The streamed
tree lands in `/srv/artex/src/` (repo scripts only, no secrets).

(d) **Restore is complete.** RUNBOOK §2.4 now: (i) states the canonical path is a **fresh
VM** — the backup is self-sufficient, so do not reattach the original data disk; (ii) names
the three backup blobs explicitly — `<prefix>/artex.dump`, `<prefix>/artex.keys.tar`,
`<prefix>/artex.data.tar` (prefix = run timestamp); (iii) adds the previously-missing step
restoring the `data/` tar (traffic index, transcripts, task records — everything under
`/srv/artex/data` except `pgdata`).

(e) **Foundry key rotation covered.** RUNBOOK §2.6 gains a Foundry-key step: renew with
`az cognitiveservices account keys regenerate --key-name Key1`, update KV
`artex-foundry-key` (via `--file`/stdin — D-25b), re-materialise `.env`, restart. Because
`setup-secrets.ps1` skips existing secrets by design, it will **not** self-heal a stale key.

(f) **ufw/Docker FORWARD interaction handled explicitly.** ufw ships
`DEFAULT_FORWARD_POLICY=DROP`, which can break Docker bridge egress (rule ordering varies
with the nft backend). cloud-init sets `DEFAULT_FORWARD_POLICY=ACCEPT` in
`/etc/default/ufw`: on a single-NIC host, FORWARD only carries bridge↔eth0 traffic that
Docker requires, and IMDS isolation is enforced by the explicit `DOCKER-USER` drops — not by
the FORWARD policy. §1.4's scan-egress test is the gate.

(g) **Wording hygiene (no behaviour change):** ARCHITECTURE's "version pin lives in exactly
two places" corrected (the pin now also lives in `pins.txt`); the repo grep audit
scope clarified to *pinning usage* (`:0.7.2` image refs, `-Tag 0.7.2`) rather than historical
prose ("verified against upstream 0.7.2" stays legitimate); D-13's "scp" wording marked
superseded (above); D-20 notes the Foundry project is UI-only (above); `setup-secrets.ps1`
filters `account deployment list` to the `foundryModelName` deployment; RUNBOOK §3 notes the
custom role definition (subscription-scoped) and the CI Entra app (if created) survive
`az group delete`.

**Why:** Each gap would bite in production: an unspecified digest mechanism makes D-22
unimplementable as written; a ufw/NSG contradiction can silently break the agent the whole
run-command deploy model depends on; two `deploy.sh` sources drift; an incomplete restore
procedure loses `data/` contents or fails at an unspecified blob name; a rotated Foundry key
fails LLM calls with no documented fix.

**Rejected:** embedding `deploy.sh`/`backup.sh` as heredocs inside `bootstrap.sh` (single
file, but unlintable and hard to review); resolving digests at deploy time without a
committed pin file (nothing in the repo records what is running — unauditable).

## D-27 — Foundry model: GPT-6 Luna, Data Zone Standard, 50k TPM starting quota

**Decision:** (a) **Model** — the Foundry deployment is **`gpt-6-luna`** (GPT-6 Luna, Direct
from Azure) @ version **`2026-09-22`**, with ARM model format **`OpenAI`** (new bicepparam
`foundryModelFormat` — the deployments API requires `properties.model.format`). GPT-6 Luna is
OpenAI's efficient GPT-6 reasoning model: 1,050,000-token context, 128k output cap,
text+image input, Chat Completions + Responses APIs, GA, retires **2028-03-11**. (b)
**Deployment type** — SKU **`DataZoneStandard`**: serverless pay-per-token with inference
confined to the **EU data zone** (Azure EU Data Boundary). Chosen over `GlobalStandard`
(processing in *any* Azure region) because ARTEX prompts carry the most sensitive data in the
system — discovered credentials, target topology, exploit output — and the platform's premise
is sovereignty (D-01…D-25). Sweden Central supports `gpt-6-luna` Data Zone Standard (verify
at apply time). (c) **Capacity** — `foundryCapacity` default **`50`** = **50,000 TPM**. Under
Foundry's quota model (RM API ≥ `2023-05-01`) the deployment's `capacity` field *is* the rate
limit: `1` = 1,000 TPM, `50` = 50,000 TPM. Deliberately conservative — read
the real limits off the live deployment (`az cognitiveservices account list-models`,
`az cognitiveservices usage list --location <region>`) and tune. (d) **Cost wording
corrected** — D-20's "bounded by the deployment's capacity" overstates: the TPM cap bounds
the *rate*, not total spend; a sustained runaway agent bills at (TPM cap × duration). Hard
ceilings would need Azure Cost Management budgets (out of scope); the real bounds are the TPM
rate limit + ARTEX task budgets. Long-context usage bills at a separate, higher rate tier
(verify exact figures on the pricing page before first apply).

**Supersedes (in part):** D-20's defaults (model `gpt-4.1` @ `2025-04-14`, SKU
`GlobalStandard`, capacity `1`). D-20's *mechanism* is unchanged: account + project +
deployment in Bicep, ARTEX via the account's OpenAI-compatible endpoint, four env vars from
KV, `disableLocalAuth: false`, account-key blast radius accepted (D-24). The model stays a
bicepparam parameter — swapping at the 2028-03-11 retirement is a params edit, not code.

**Why:** Luna is the cost-efficient GPT-6 tier built for high-volume agent workloads; the
1.05M context suits pentest-report and codebase analysis. Data Zone keeps inference inside
the EU data boundary, matching the sovereignty posture. 50k TPM is a floor to be validated
against the live deployment, not a committed ceiling.

**Rejected:** (a) `GlobalStandard` — better quota and first-launch access, but prompts
processed in any Azure region; rejected on data-residency grounds for this workload;
(b) `DataZoneProvisionedManaged` (PTU) — reserved hourly capacity is wrong for a bursty
single-tenant platform; (c) DeepSeek-V4.1-Flash-1017 — evaluated, then dropped
in favour of GPT-6 Luna; (d) a separate "long-context" deployment — none exists; the 1.05M
window is one model with context-tier pricing.

**Operational notes:** shared serverless capacity → expect occasional 429s under load;
ARTEX's `ARTEX_LLM_REQUEST_TIMEOUT` / stream-idle env vars are the mitigation. The endpoint
host is fetched from `account show` into KV, so either the `.services.ai.azure.com` or the
`.openai.azure.com` host works. Deployments carry a content-filter policy (`raiPolicyName`,
default `Microsoft.DefaultV2`) that can reject exploit-generation prompts with 400s —
model-independent; evaluating a custom filter policy is a compliance decision, not made
here. Pre-apply checks (RUNBOOK §1.1): `az cognitiveservices model list --location <region>`
(model exists) **and** `az cognitiveservices usage list --location <region>` (quota
headroom for the SKU).

## D-28 — Operator-chosen resource suffix replaces the `uniqueString` hash

**Decision:** The three **globally-scoped** resource names — storage `artexst<suffix>`, Key
Vault `artex-kv-<suffix>`, and Foundry account `artexai<suffix>` — are built from a
configurable `resourceSuffix` Bicep parameter (required, no default) instead of
`uniqueString(resourceGroup().id)`. The suffix is set in the committed `infra/main.bicepparam`
(default **`env`**, identifying the deployment as the ARTEX environment). It must be **1–15
lowercase letters/digits, no hyphens**: the Key Vault name (≤24 chars total, so `artex-kv-` +
suffix caps the suffix at 15) is the binding length constraint, and the storage account forbids
hyphens outright. `scripts/deploy-azure.ps1` validates the character set **case-sensitively**
before applying, so a bad value fails fast with a clear message instead of a cryptic Azure
deploy-time name error. Region-local names (VNet `artex-vnet`, subnet, NSG `artex-nsg`) keep
the `${prefix}-…` form and are unaffected — only the three globally-unique names carry the
suffix.

**Supersedes (in part):** D-06's "all resources derive names from the prefix" — the
globally-scoped names now derive from `prefix` **and** `resourceSuffix`. The prefix still drives
every name, including the storage/foundry/kv name fragments.

**Why:** The VM-side scripts (`bootstrap.sh`, later `backup.sh`) must rebuild the Key Vault and
storage names **on the VM** to fetch secrets and write backups. The VM's system-assigned
identity holds only **per-secret** *Key Vault Secrets User* assignments (D-11/D-15), so it can
neither `az keyvault list` to discover the vault name nor recompute `uniqueString` (a Bicep hash
of the RG id — not derivable in bash). Handing the suffix to the script (`bootstrap.sh -Suffix`)
rebuilds `artex-kv-<suffix>` with **no extra Azure permissions and no discovery call**, and
makes the names human-readable and stable across redeploys.

**Trade-off (accepted):** `uniqueString` gave per-RG uniqueness for free; a chosen suffix
occupies the **global Azure namespace**, so the operator must pick one unique enough that
`artexst<suffix>` / `artex-kv-<suffix>` / `artexai<suffix>` are not already taken — otherwise
the deploy fails with a name-conflict error and the suffix changes. The default `env` is
generic and may collide; a consumer hitting a conflict edits `resourceSuffix` (e.g. `env2`, or
initials + project).

**Rejected:** (a) keeping `uniqueString(resourceGroup().id)` — the VM cannot recompute it and
the VM identity cannot discover the vault name (the core motivation); (b) prompting for the
suffix at deploy time instead of committing it — idempotency requires the **same** suffix
across redeploys, and a prompted value would rename the globally-scoped resources and orphan
the first set.
## D-29 — Deployment compose invocation: `docker-compose.ghcr.yml` alone, plus the bootstrap override

**Decision:** All VM-side `docker compose` operations (bootstrap first start, `deploy.sh`
updates, `backup.sh` `pg_dump`, restore) use the **validated invocation**:

```
docker compose --project-directory /srv/artex --env-file /srv/artex/.env \
  --file /srv/artex/app/docker-compose.ghcr.yml \
  --file /srv/artex/overrides/pgdata-path.yml <subcommand>
```

Upstream's `docker-compose.yml` and `docker-compose.ghcr.yml` are **alternative standalone
files, not a base + overlay** (verified against the v0.7.2 clone): the former builds images
from source (`build:` sections, `image: artex:local`) and bind-mounts `./skills`; the latter
pulls `ghcr.io/baarai/*` images and mounts no skills. Merging both under
`--project-directory /srv/artex` would (a) resolve `./skills` to the nonexistent
`/srv/artex/skills`, silently emptying the panel's skills directory, and (b) leave
`build:`-era `image:` names that never match the digest-pulled tags. The ghcr file **alone**
plus `overrides/pgdata-path.yml` (written by `bootstrap.sh`, not repo-shipped) is correct:
the override redefines the named `pgdata` volume with bind `driver_opts` onto
`/srv/artex/data/pgdata` and bind-mounts `/srv/artex/app/skills` into the panel container
(the Dockerfile bakes the same `skills/` tree, so behaviour matches the built image).
`--project-directory` + `--env-file` are required because the compose files live under
`/srv/artex/app/` while `.env`, `data/`, and `keys/` live under `/srv/artex/` — verified
empirically with `docker compose config` (paths resolve, `:?`-guarded vars substitute,
volume merges concatenate).

Earlier wording in `docs/ARCHITECTURE.md` ("docker-compose.yml + docker-compose.ghcr.yml
overlay") and the two-file restore command in `docs/RUNBOOK.md` §2.4 predated this
verification and were **corrected here** (flagged for review per AGENTS.md; the restore
command as written would also have failed the `POSTGRES_PASSWORD:?` guard because it never
loaded `/srv/artex/.env`).

**Also recorded (implementation detail, same verification pass):** `bootstrap.sh` writes
`/srv/artex/artex.conf` (mode 0644) holding the deployment's resource names (`PREFIX`,
`SUFFIX`, `KV_VAULT`, `STORAGE_ACCOUNT`, `BACKUP_CONTAINER`) so `backup.sh` can rebuild the
storage-account name without discovery permissions the MI does not have (the D-28
motivation). `.env` stays pure compose input.

**Rejected:** (a) merging both upstream compose files — breaks skills and image names as
above; (b) shipping `pgdata-path.yml` in this repo — it encodes VM-side absolute paths and
is generated by bootstrap where the layout is created; (c) symlinking `/srv/artex/skills →
app/skills` instead of the override mount — same effect but an extra invisible mutation.

## D-30 — "Deploy to Azure" button via a generated rolling GitHub release

**Context.** A README "Deploy to Azure" button lets a third party deploy
their own instance into their own subscription through the Azure Portal, with a
minimal parameter form. Constraints: Bicep stays the source of truth; no
restructuring of the infrastructure.

**Verified facts.**
- The Microsoft "Deploy to Azure" button only fetches **ARM JSON** from a
  publicly reachable HTTPS URI (MS Learn: *Deploy to Azure button*); remote
  Bicep is explicitly unsupported (open requests Azure/bicep #2369, #7168).
  A compiled template step is therefore unavoidable.
- The portal fetches the template **anonymously**, so the repository must be
  **public** for the button to work. If it is private, or the `template`
  release asset is missing, the portal fetch fails and the CLI path in the
  README is the supported one.
- `infra/main.bicep` is already button-friendly: `targetScope = 'resourceGroup'`,
  no secrets in the template (KV secrets are generated post-deploy by
  `setup-secrets.ps1`; the Foundry key/endpoint/model are fetched, not set),
  rich `@description`s, and defaults on everything except `prefix`,
  `resourceSuffix`, and `sshPublicKey`.

> **Correction (verified 2026-12).** `prefix` now has a default (`'artex'`), so the template
> has **two** required parameters — `resourceSuffix` and `sshPublicKey` — not three.
> Confirmed against the compiled ARM: `az bicep build --file infra/main.bicep` emits
> `defaultValue` for 15 parameters and none for those two. The bullet above is left as
> written (history stays auditable); treat **two** as correct. This does not change any
> D-30 decision — the button contract, the rolling `template` asset, and the minimal-form
> intent all stand.

**Decision.**
1. **Publication:** compile `infra/main.bicep` → `main.json` and publish it as
   the asset of a **rolling GitHub release tagged `template`**
   (`releases/download/template/main.json` — a stable tag, not `latest`, so
   future releases cannot shadow it). Generated by
   `.github/workflows/publish-template.yml` (push to `main` touching
   `infra/main.bicep`, plus `workflow_dispatch`) and manually by
   `scripts/publish-template.ps1` for humans. The JSON is never committed
   (already gitignored); Bicep remains the single source of truth.
2. **No secrets, no Azure access in CI.** `az bicep build` is offline
   compilation; the workflow uses only `GITHUB_TOKEN` with `contents: write`.
   This is deliberately separate from the optional GitHub deploy layer
   (D-10, not implemented): no OIDC, no `production` environment, no
   subscription access.
3. **Minimal form:** `param prefix` gains a default `= 'artex'` (matching
   `main.bicepparam`) so the portal shows only two required fields —
   `resourceSuffix` (D-28 guidance already in its description) and
   `sshPublicKey` (no default, D-06; a public key, so no `@secure()` needed —
   the portal masks it regardless). The other ~13 parameters arrive
   pre-filled.
4. **Honest scope in the README:** the button provisions infrastructure only.
   Secret generation (`setup-secrets.ps1`), NSG access (`allow-ip.ps1`), and
   VM bootstrap (`bootstrap.sh`, RUNBOOK §1.2–1.4) remain required and are
   stated next to the button. ARM cannot do them cleanly here: random secret
   generation has no clean ARM story and the design keeps it operator-side;
   bootstrap is an SSH flow, not a deployment (a `customScriptExtension` would
   mean sudo scripts inside the template — the restructuring this repo avoids).
5. **Portal-path prerequisites** (documented): Contributor **+** role-assignment
   rights (the template defines a custom role and assigns it), quota for
   `Standard_D4s_v5` + `DataZoneStandard` 50, region-dependent model
   availability (D-27 — keep `swedencentral` unless verified).

**Rejected:** (a) a public companion repo holding only the JSON — unnecessary
once the main repo goes public; adds a second repo to keep in sync; (b)
Azure Storage `$web` public container — an Azure resource that itself needs
provisioning/auth (chicken-and-egg for the first deploy); (c) committing
`main.json` to the repo — build output in git history and a drift risk; the
release asset is disposable and regenerable; (d) contributing to
`Azure/azure-quickstart-templates` — external review and upstream ownership of
naming conventions (D-06/D-28).

**Known risk / fallback.** The portal must follow the GitHub release-download
redirect (302 → signed asset URL) when fetching anonymously. If the portal
ever fails to fetch that URL, the fallback is to also publish the JSON to a
`raw.githubusercontent.com` path (requires committing or Pages-hosting it);
record a superseding entry if that fallback is ever needed.

## D-31 — Role definitions and secret-scoped assignments live in the operator scripts, not the template

**Context.** A pre-deploy review of the whole tree found two things in
`infra/main.bicep` that would have failed the **first** `az deployment group create`:

1. The custom *Storage Backup Writer* role **definition**
   (`Microsoft.Authorization/roleDefinitions`) was declared in a
   `targetScope = 'resourceGroup'` file with
   `assignableScopes: [subscription().subscriptionId]`. A role definition is a
   **subscription-scoped** resource. Bicep cannot express that from an
   RG-scoped file — adding the correct `scope: subscription()` is rejected at
   build time with **BCP139** ("You must use modules to deploy resources to a
   different scope"), and omitting it leaves the resource with no scope, which
   ARM cannot place in a resource group.
2. Six `Microsoft.Authorization/roleAssignments` were scoped to individual Key
   Vault **secrets** (`artex-pg-password`, `artex-runner-token`,
   `artex-secret-key`, `artex-foundry-key`, `artex-foundry-endpoint`,
   `artex-foundry-model`). Those secrets are created **after** the deployment,
   by `scripts/setup-secrets.ps1` (D-19b/D-20 — values are generated
   operator-side and must never exist in a template or a repo). A role
   assignment scoped to a secret resource therefore cannot resolve at deploy
   time: the scope does not exist yet. This also contradicted the ordering in
   RUNBOOK §1.1 (apply) → §1.2 (setup-secrets).

**Decision.** Split ownership by *when the thing can exist*:

- **`infra/main.bicep`** keeps only resource-group-scoped resources, including
  the container-scoped backup role **assignment**. It references the custom role
  definition by its fixed GUID through
  `subscriptionResourceId('Microsoft.Authorization/roleDefinitions', …)` —
  the same pattern already used for the built-in *Key Vault Secrets User* role.
- **`scripts/deploy-azure.ps1`** creates the role **definition** before
  deploying, idempotently (`az role definition show` → create only if absent).
  Because it is subscription-scoped it also survives `az group delete`, which
  is exactly the orphan behaviour RUNBOOK §3 already documented.
- **`scripts/setup-secrets.ps1`** creates each per-secret *Key Vault Secrets
  User* **assignment** immediately after ensuring that secret exists, detecting
  and skipping assignments already present. The least-privilege guarantee is
  unchanged: still one assignment per secret, never one per vault (D-20) — only
  the creator moved.

**Why.** Both changes preserve the security property exactly (per-secret
scoping, no-delete backup role) while making a first deploy possible. Putting
the missing pieces in the scripts that already own the prerequisite resources
is the smallest change; the alternatives were worse.

**Rejected:** (a) moving the whole template to `targetScope = 'subscription'`
— a large restructuring for one resource, and it changes the resource-group
boundary the rest of the design assumes; (b) a nested subscription-scoped Bicep
module — works, but adds a module file and a second deployment surface to keep
in sync for a single role definition; (c) granting *Key Vault Secrets User* on
the whole vault instead of per secret — simpler, but it would let a compromised
VM read any secret later added to the vault, reversing D-20; (d) creating
placeholder secrets in the template so the assignments resolve — it would put
deploy-time secret resources in ARM state that `setup-secrets.ps1` then has to
"never regenerate" around.

**Note.** This entry supersedes the placement (not the substance) of the
per-secret assignments and the custom role definition described in earlier
entries. Their rationale stands; only *where* they are declared changed.

---

## D-32 — Ubuntu 24.04 image reference: correct offer/sku, and pin the version

**Decision:** The VM image reference is publisher `Canonical`, offer
`ubuntu-24_04-lts`, sku `server` (the gen2 SKU), with `imageVersion` **pinned**
to `24.04.202612220` in `infra/main.bicepparam`. This supersedes the offer/sku
recorded in D-12 and D-25d(d). Everything else in those entries stands — in
particular that `allowExtensionOperations` is an image feature and not a VM
property, and that the image is Ubuntu 24.04 LTS gen2.

**Why:** The offer and sku previously specified — `0001-com-ubuntu-server-noble`
/ `24_04-lts-gen2` — **do not exist** in the Azure Marketplace catalog. A VM
create against them fails, and the VM is the central resource the whole
deploy hangs off, so this broke provisioning outright. For 24.04 Canonical
dropped the `0001-com-ubuntu-server-<codename>` scheme that 22.04 used; their
own documentation lists Server / AMD64 / **Gen2** as
`Canonical:ubuntu-24_04-lts:server:latest`, with `server-gen1` as the gen1
variant.

**Evidence** (read-only `az vm image list` against the target subscription):

| Offer | Images returned |
|---|---|
| `0001-com-ubuntu-server-noble` (as previously specified) | **0** |
| `0001-com-ubuntu-server-jammy` (22.04, control) | 631 |
| `ubuntu-24_04-lts` (newly specified) | 683 |

The jammy row is the control that makes the empty noble result meaningful: the
`0001-com-ubuntu-server-*` scheme is queryable and returns data for 22.04, so
noble's empty result reflects a missing offer rather than a broken query. Under
`ubuntu-24_04-lts` the `server` SKU has 120 x64 versions, newest
`24.04.202612220` with `imageState: Active`.

**The version is now pinned rather than `latest`.** D-12 called for a pinned
version but the parameter defaulted to `latest` and `main.bicepparam` did not
override it, so a first apply would have taken whatever Canonical published
that day. That defeats reproducibility and quietly desynchronises the deployed
OS from the image digests pinned in `scripts/pins.txt`. Bumping is a deliberate
edit to `main.bicepparam`, with the listing command recorded in that file.

**Rejected:** (a) leaving the reference as-is and pinning only the version —
pointless, since the offer does not resolve; (b) setting `imageVersion =
'latest'` with the corrected offer — still floating, and still defeats the
pin; (c) moving to 25.x/26.x or a different distro — out of scope, and 24.04
LTS is the supported baseline the rest of the design assumes; (d) pinning a
`server-gen1` SKU — the design is gen2 (UEFI), and gen1 would change the boot
contract cloud-init and the disk layout rely on.

**Note.** This entry supersedes the *offer and sku* in D-12 and D-25d(d), and
the *default value* of `imageVersion`. It does not revisit the choice of Ubuntu
24.04 LTS gen2 itself, nor the D-25d point about extension operations.

---

## D-33 — The GitHub deployment layer is permanently out of scope

**Decision.** This repository keeps exactly one workflow,
`.github/workflows/publish-template.yml`. There is **no deployment CI** and none will be
added: no `infra.yml`, no `deploy.yml`, no `scripts/setup-github.ps1`, no Entra app
registration, no OIDC federated credential, no `production` GitHub environment, and no Azure
repo secrets. Deployment is the operator CLI (`scripts/deploy-azure.ps1`) or the README
"Deploy to Azure" portal button (D-30).

**Why.** D-10 deferred the CI layer on the grounds that "the local path must be proven and
complete first; CI is a convenience, not a requirement." The local path is now complete and
verified offline, so the remaining question is whether that convenience is worth its cost —
and it is not, for this repository:

1. **Nothing was ever built.** `.github/workflows/` contains one file and
   `scripts/setup-github.ps1` never existed. This decision removes planned work and
   documentation that described it; it deletes no working pipeline.

2. **The cost is a standing credential surface.** Wiring CI deploys means an Entra app
   registration plus an OIDC federated credential that a remote actor can assume, and repo
   secrets holding the identifiers. The blast radius of a compromised dispatch is documented
   in D-23: dispatch → `run-command` → root on the VM → read Key Vault secrets through the
   VM's managed identity. That is a lot of machinery and a lot of attack surface to protect,
   for a single VM that one person operates.

3. **The threat model got worse, not better, once the repo goes public.** A public
   `workflow_dispatch` trigger plus a credential that can reach a VM as root is exactly the
   combination this design has been avoiding since D-10 and D-23.

4. **The capability is genuinely redundant.** The portal button already triggers a
   deployment from a browser or a phone; `deploy-azure.ps1` does the same from a terminal;
   and both run the identical template. A CI path would be a third way to do something
   already covered two ways.

5. **D-10's own condition was met.** Once the local path is proven, CI is optional. Declining
   it is the honest reading of that rationale, not a departure from it.

**What this does not change.** D-10's reasoning stands as written — it is the record of why
the layer was optional in the first place, and this entry is where the option was declined.
D-23's required-reviewer gate is not reversed; it simply has no subject left, because no
workflow remains that could dispatch to a VM. If a deployment workflow is ever wanted, it
needs a new entry superseding this one and explicit owner approval — see `AGENTS.md`.

**Rejected:** (a) keeping the CI layer as documented-but-unbuilt — that is what the previous
state did, and it left `docs/RUNBOOK.md` §1.5 describing a script that does not exist, with
an operator following it hitting a dead end; (b) implementing it now to have the option —
building it to avoid deciding would add the credential surface with no proven need;
(c) keeping only a `what-if` workflow with no apply path — safer, but it still needs the
same Entra app and OIDC identity, so most of the cost buys a preview of something the
operator can already run locally in seconds; (d) deleting D-10 and D-23 — this repo does not
rewrite history; the trail stays auditable.

**Applied to:** `docs/ARCHITECTURE.md` (layout tree, deployment model table, secret handling,
CI least privilege, version pin — now two places not three, portability note),
`docs/RUNBOOK.md` (§1.5 rewritten as a pointer, §1.4 "do not proceed to CI deploys",
§2.2 pin bump, §3 orphans), `AGENTS.md`.

## D-34 — Managed identity cannot authenticate the LLM call; Entra ID is control-plane only

**Decision:** the application's calls to Azure AI Foundry authenticate with a **Foundry key**
(the admin account key for now, a manually-created **scoped key** as the documented upgrade
path — D-20, D-24). Azure **Entra ID / managed identity is used for infrastructure identity
only**: the VM's system-assigned identity fetches Key Vault secrets at bootstrap and holds the
DSN role assignment. It is not, and cannot be, the credential for the model call. This entry
records *why the question is closed*, so it is not re-litigated by a future contributor who
notices the asymmetry — "infra auth is passwordless, why is the LLM call not?"

Two independent blockers, both verified rather than assumed:

1. **ARTEX cannot speak Entra ID.** Upstream has **no Azure SDK** in `go.mod` (so no `azidentity`
   credential chain anywhere). The provider set is `anthropic | openai | openai-responses |
   ollama | bedrock-gateway`; `llmpool/pool.go` types the provider as
   `Format string // "anthropic" | "openai"`; and `agent/bedrock_gateway.go` sets a **static**
   `Authorization: Bearer <key>` header with no token refresh. Foundry's
   OpenAI-compatible surface accepts a key Bearer, but not an AAD-issued one, and ARTEX would
   never obtain a fresh token even if the endpoint would accept it. The only Azure identity path
   in ARTEX is GHCR image pull via `id-token` — a different plane entirely.
2. **The obvious workaround fights this repo's own hardening.** A sidecar proxy that mints
   AAD Bearer tokens from the VM's MI token and presents them to ARTEX as a local key would need
   to reach IMDS from the Docker network — which is precisely the path D-14 blocks.
   `infra/cloud-init.yml` drops Docker-bridge → `169.254.169.254` in `DOCKER-USER`, re-asserted
   by the `artex-imds-isolation` unit. Making MI work for the model plane therefore requires
   *weakening the control that stops a compromised container from minting tokens* — trading a
   documented, bounded risk (D-24) for a worse one.

**Why:** key auth is the only path that works with unmodified upstream ARTEX, and it preserves
D-15's "no secrets in repo/CI/Bicep" invariant — the key lives in Key Vault, fetched by MI. The
admin-key blast radius is recorded and accepted in the D-24 register with concrete mitigations
(TPM rate limit, task budgets, closed NSG) and a concrete upgrade (scoped key: expiry + model
restriction). That is an honest, bounded trade, not an oversight.

**Rejected:** (a) forking or patching ARTEX to add an AAD credential chain — largest maintenance
cost, and it diverges from the pinned upstream images that D-01 depends on; (b) the MI-to-Bearer
sidecar proxy — requires punching an IMDS hole through D-14, i.e. the hardening would be
inverted to serve it; (c) private endpoints for Foundry as a substitute — orthogonal: they move
the model plane off the public internet but change nothing about *authentication*, and would
sever the `ai.azure.com` studio UI with no Bastion to reach it; (d) leaving the asymmetry
undocumented — that is the failure this entry exists to prevent.

**Revisit if:** upstream ARTEX adds an Azure/Entra provider, or Foundry's OpenAI-compatible
endpoint gains AAD auth that a static client could use with a refresh loop. Either would make
(a) or (b) worth re-costing; neither is a reason to reopen this one today.

**Applied to:** this entry is the record. `docs/SECURITY.md` (accepted-risk register) and
`docs/ARCHITECTURE.md` (Foundry auth note) already describe the key path correctly and gain a
pointer to D-34 rather than a rewrite.

## D-35 — Public IP: Standard SKU is static-only; D-05's dynamic premise is superseded

**Decision:** the VM's public IP is a **Standard SKU, Static** allocation
(`publicIPAllocationMethod: 'Static'` in `infra/main.bicep`). This entry supersedes
D-05's *dynamic* premise; D-05's other content (no Basic SKU, IP is a plain SSH
destination) still stands.

**Why:** found in the fresh-eyes review before any live deployment. Standard SKU
public IPs support **static allocation only** — Basic SKU (the dynamic one) was
retired on 2025-09-30 — so the template's `Standard` + `Dynamic` combination is
rejected by ARM at deploy time. `az bicep build` does not catch it (it is a
resource-provider validation, not a schema error), so the first `deploy-azure.ps1
-Action apply` would have failed at PIP creation. The pricing table in
`docs/COSTS.md` already assumed static ($3.65/mo), which the dynamic wording in
D-05/ARCHITECTURE.md contradicted.

**Consequences (recorded so nobody re-derives them):**

- The address is **retained across stop/start** (`az vm deallocate` / `start`) —
  better than D-05 assumed for operator ergonomics; `allow-ip.ps1` only ever
  tracks the *operator's* IP anyway.
- It still changes if the PIP resource itself is deleted (e.g. full `az group
  delete` + re-provision) — the RUNBOOK's "re-query the VM IP after rebuild"
  guidance stays valid for that case.
- Cost is the documented $3.65/mo static-Standard line in COSTS.md; D-05's
  "~$3–5/month saved" no longer applies and is not recoverable without Basic SKU,
  which no longer exists.

**Rejected:** (a) Basic SKU dynamic — retired by Azure; (b) no public IP at all
(SSH via private connectivity) — out of scope, would need Bastion or a second
path, both excluded by constraints; (c) leaving `Dynamic` and hoping ARM
normalises it — ARM validates and fails; a deploy blocker is not a style choice.

**Applied to:** `infra/main.bicep` (PIP resource), `docs/ARCHITECTURE.md` (Azure
resources table), `docs/SECURITY.md` (accepted-risk register "Dynamic IPs" row).

## D-36 — pins.txt gains an optional source-commit column; deploy.sh verifies it

**Decision:** `scripts/pins.txt` entries may carry an **optional third column** — the
ARTEX source commit SHA that `<image>:<tag>` pointed at when the digests were resolved.
When present, `scripts/deploy.sh` verifies the checked-out source SHA matches it before
updating `.env`, and refuses on mismatch.

**Why:** found in the fresh-eyes review. `deploy.sh` digest-pins the *images* but only
tags the *source* (`git fetch --tags` + checkout). A git tag is mutable: a force-pushed
or moved upstream tag could ship different source than the pinned images were built
from, silently breaking the "what you see is what you run" guarantee D-26 exists for.
The source pin closes that gap. It is optional because this repo has not yet resolved
SHAs for v0.7.2 — adding fabricated SHAs would be worse than the gap (an unverified pin
that fails on first deploy). **Action item for the next release bump: resolve and record
the source commit SHA for every pinned tag in the same change that updates the digests.**

**Rejected:** (a) mandatory SHA column — would break existing deployments until SHAs are
backfilled; (b) verify tag→commit against the GitHub API in `deploy.sh` — adds a
network+API dependency to the VM deploy path for something the pins file can carry
offline; (c) nothing — leaves the tag-mutability gap open.

**Applied to:** `scripts/pins.txt` (format), `scripts/deploy.sh` (`sha_for` + post-checkout
verification).

## D-37 — Operator vault access and per-secret MI grants live in setup-secrets.ps1, via ARM REST

**Decision:** `setup-secrets.ps1` (not Bicep) owns both pieces of data-plane access for a
fresh deployment:

1. It first ensures the **caller** holds *Key Vault Secrets Officer* on the vault
   (idempotent, and it polls until the data plane honours the grant).
2. It then grants the VM managed identity *Key Vault Secrets User* **per secret** using
   `az rest` PUT/GET against the `roleAssignments` API (`2022-04-01`) at each
   `…/secrets/<name>` scope, with a **deterministic assignment GUID** derived from
   SHA256 of `secretId|principalId|roleDefinitionId` and a GET pre-check.

The body of each PUT is written to a 0600 temp file and passed as `--body @file`
(PowerShell mangles JSON quotes in native-exe arguments, so an inline `--body` is not
valid JSON to az, and ARM rejects it with `Unsupported Media Type`).

**Why:** found during the first live deployment. A freshly provisioned vault has **zero**
data-plane role assignments, and subscription-level Owner does **not** imply Key Vault
data-plane access — the operator could not read back the secrets the script had just
stored, and §2.6 rotation needs write access. A role assignment scoped to a secret
resource cannot be expressed in the template either, because the secret does not exist at
deployment time (same reasoning as D-31, which this extends). The `az rest` route was
forced by az CLI 2.90.0: `az role assignment create` has no `--role-definition-id` flag,
and `--scope` on nested Key Vault secret paths fails subscription resolution
(`(MissingSubscription)`) at every scope tested. ARM does not de-duplicate the same
scope+principal+role carried under different assignment names, so the assignment name is
a deterministic GUID and the GET pre-check makes re-runs safe. The correct built-in GUID
for *Key Vault Secrets User* is `4633458b-17de-408a-b874-0445c86b69e6`.

**Rejected:** (a) operator access via Bicep — impossible for the same timing reason, and
the caller is not a deployment input; (b) `az role assignment create --scope …` — broken
in az 2.90.0 (MissingSubscription) and cannot name custom assignments; (c) random
assignment names — re-runs would accumulate duplicate grants under different names;
(d) a vault-wide (not per-secret) MI grant — violates the least-privilege shape of D-11/D-20.

**Applied to:** `scripts/setup-secrets.ps1` (`Ensure-OperatorVaultAccess`,
`Ensure-KvSecretRoleAssignment`), `docs/RUNBOOK.md` §1.2 (operator-access step) and §4
(troubleshooting row for a failed secrets run).

## D-38 — ARTEX_SECRET_KEY is stored as 64-char lowercase hex, not base64url

**Decision:** `artex-secret-key` is generated as **32 random bytes encoded as lowercase
hex** (64 chars). `artex-pg-password` and `artex-runner-token` keep base64url (no
padding). The existing live value was migrated to hex by **re-encoding the same 32
bytes** — the key material was not regenerated.

**Why:** found during the first live bootstrap. The ARTEX panel's "secrets at rest"
decoder rejects unpadded base64url with `ARTEX_SECRET_KEY must be 32 bytes, base64 or
hex encoded`, and the panel crash-looped until the value was re-encoded. Hex is chosen
over padded standard base64 because it contains no characters (`+ / =`) that could ever
need quoting in `.env`, preserving the "safe inside .env values" property the base64url
choice existed for. The other two secrets are consumed verbatim by Postgres and the
runner-token handshake, which accept any character set, so they were left alone —
changing them would have forced a second credential migration for no gain.

**Rejected:** (a) padded standard base64 — works, but reintroduces `+ / =` into `.env`
values; (b) regenerate a fresh secret key instead of re-encoding — violates the
"never regenerate" invariant (SECURITY.md) when the key material itself is fine;
(c) patch the app's decoder — upstream image, digest-pinned (D-26).

**Applied to:** `scripts/setup-secrets.ps1` (`New-RandomHexSecret`, per-name selection in
the app-secrets loop), `docs/SECURITY.md` (secret-generation bullet), live KV value
(`artex-kv-env/artex-secret-key`, re-encoded 2026-12-30).

## D-39 — Open-source readiness: disclosure policy, CONTRIBUTING, and a lint-only CI workflow

**Decision:** Three additions prepare the repository for going public (owner-approved,
2026-12-30):

1. A root **`SECURITY.md`** — the vulnerability-disclosure policy (private vulnerability
   reporting; no published email). It is deliberately separate from `docs/SECURITY.md`,
   which remains the hardening contract for the deployed system.
2. A root **`CONTRIBUTING.md`** — read order, hard rules, the offline verification suite.
3. **`.github/workflows/lint.yml`** — a **lint-only** CI workflow: `bicep lint` on
   `infra/main.bicep` plus PSScriptAnalyzer on `scripts/`. `permissions: contents: read`,
   no Azure login, no OIDC, no secrets. **This is not a deploy workflow; D-33 is
   unaffected** — but it supersedes the AGENTS.md statement that `publish-template.yml` is
   the *only* workflow in the repo.

The PowerShell job fails on **Error-severity findings only**.

**Why:** the repo is preparing for open-source release, and public repos are expected to
have a disclosure path, contribution guidance, and at least minimal CI. A lint workflow
has no credentials and no write scope, so it adds no credential surface — the concern that
killed deploy CI under D-33 does not apply. Error-only severity because `scripts/*.ps1`
carry **0 Error** findings from PSScriptAnalyzer (Warning count moves with script edits —
42 at the 2026-12-30 pre-publication review), and every Warning is a deliberate, reviewed
choice: `Write-Host` for operator-facing coloured output, no BOM (`.gitattributes` forces
LF), plain functions without `ShouldProcess`, and plural function nouns. Failing on Warning
would force a rewrite of reviewed code for no security or correctness gain. Root-level
`SECURITY.md` because GitHub only auto-detects it there (Security tab → private
vulnerability reporting); no personal
email is published anywhere, consistent with the 2026-12-30 PII audit that removed the
only leak (a personal Gmail in commit metadata).

**Rejected:** (a) failing CI on Warning severity — rewrites deliberate patterns (above);
(b) a PSScriptAnalyzer settings file suppressing individual rules by name — more moving
parts and more drift than one severity policy, and it would hide future Warnings that
might matter; (c) putting the disclosure policy inside `docs/SECURITY.md` — GitHub does not
auto-detect it there, and that file is the hardening contract; (d) extending CI to the full
offline verification suite (`bash -n`, YAML parse, `az bicep build`) — deferred: the Bicep
build is already exercised by `publish-template.yml`, and the local suite remains the
definition of done until there is demand for it in CI; (e) linting `main.bicepparam` — it
requires `sshPublicKey` by design (D-06), so it cannot lint standalone.

**Applied to:** `SECURITY.md` (new), `CONTRIBUTING.md` (new),
`.github/workflows/lint.yml` (new), `AGENTS.md` (Current state, Read first, Pinned
decisions, Verification), `README.md` (decision count, Documentation table, Contributing
section).

## D-40 — allow-ip.ps1 scans NSG priorities, reads ARM singular fields, and documents the multi-operator workflow

**Context:** Adding SSH access for a second operator (2026-12-30) exposed two latent
defects in `scripts/allow-ip.ps1` that the single-operator model had hidden. (1) The
script created every `tmp-ssh-*` rule at a fixed priority 300, relying on the
auto-detect sweep — which is skipped when `-IpAddress` is given — to guarantee 300 was
free. The moment a second rule existed (the first operator's own live rule at 300), any
`-IpAddress` add failed with a suppressed `az` error and no fallback. (2)
`Get-TmpSshRules` read `source`/`destination` only from ARM's plural fields
(`sourceAddressPrefixes`/`destinationPortRanges`), but ARM stores a single value in the
singular field (`sourceAddressPrefix`, `destinationPortRange`) and leaves the plural
array empty (verified against the live NSG, 2026-12-30). On the auto-detect path the
sweep therefore saw every /32 source as empty and deleted *and re-created* the caller's
own rule on every run, and the final listing printed empty `src=`/`dst=` columns.

**Decision:** (a) Priorities are now scanned at create time: a refresh keeps the
existing rule's priority; a new rule gets the lowest free priority >= 300, scanning
every rule in the NSG (not just `tmp-ssh-*`) with a hard cap of 4096.
`$TmpSshPriority` becomes `$TmpSshPriorityBase`/`$TmpSshPriorityMax`. (b) A new
`Get-NsgRules` normalises every rule through `Get-FieldValues`, which merges ARM's
plural and singular field forms (guarded by `PSObject.Properties` for Set-StrictMode
safety); `Get-TmpSshRules` filters that to `tmp-ssh-*`. The sweep now behaves as
documented — only rules whose source is not the caller's IP are removed. (c) A failed
`create` surfaces `az`'s own error output in the thrown message (`$ErrorActionPreference`
relaxed around the call so native stderr is captured instead of discarded) — the
suppressed error is what made defect (1) hard to diagnose. (d) The single-operator
assumption becomes an explicit multi-operator note in the script header and RUNBOOK
§2.1: with more than one operator, use `-IpAddress` for named adds/removes (it skips
the sweep); auto-detect still cuts other operators' rules. The NSG rule and the
`authorized_keys` entry are documented as separate grants. This supersedes only the
mechanism D-04 described ("the sweep guarantees at most one tmp-ssh rule exists");
D-04's lazy-expiry model, /32 sources, description-as-tag, and final listing are
unchanged.

**Rejected:** (a) keep the fixed 300 and make operators clear collisions manually —
the status quo, and the bug this entry fixes; (b) use `az network nsg rule update` for
the refresh path — `create` is an ARM PUT (create-or-update) and one code path beats
two branches (the refresh path is exercised live, 2026-12-30); (c) scope the sweep by
rule description or age (the alternative the old header comment proposed) — deferred:
not needed while explicit `-IpAddress` is the supported multi-operator path; (d) scan
only Allow+Inbound rules — Azure's priority-uniqueness scoping has been observed to
differ between versions; scanning every rule is safer and costs nothing at this scale.

**Applied to:** `scripts/allow-ip.ps1`, `docs/RUNBOOK.md` (§2.1), `docs/DECISIONS.md`
(this entry), `AGENTS.md` (Current state, Read first, Pinned decisions), `README.md`
and `CONTRIBUTING.md` (decision count).

## D-41 — Foundry default capacity raised 50 → 550 (first-run evidence)

**Context:** The first live deployment (2026-12-30) ran with the D-27 default of
`foundryCapacity: 50` (50k TPM). The first pen-test task exhausted that quota within
seconds of starting: a burst of `429 rate_limit_exceeded` responses ("Your requests to
gpt-6-luna ... have exceeded token rate limit"), the engine's circuit breaker tripped on
profile #1, intent retries were exhausted, and the task failed. The operator raised the
live deployment's capacity to 550 in the Foundry portal; 429s stopped immediately and
the task then progressed normally through goal decomposition and planning. Capacity is a
*rate* limit (D-27c), not a reservation or spend ceiling (D-27d), so the raise changes
no fixed cost — the Foundry account remains purely token-metered.

**Decision:** The `foundryCapacity` default in `infra/main.bicep` becomes **550**
(550k TPM), matching the capacity demonstrated to work on 2026-12-30, so a fresh
deployment of this repo reproduces a working configuration out of the box instead of
repeating the first failure. This supersedes only the **default value** recorded in
D-27 ("50k TPM starting quota"); D-27's mechanism, rationale, and historical text —
including its title — are unchanged. The parameter description records the evidence.

**Rejected:** (a) keep the default at 50 and document the manual bump in the RUNBOOK —
that makes every fresh deployment rediscover the failure the same way; (b) default higher
(e.g. 1000+) — 550 is the demonstrated value, and anything above it is untested; the
quota is per-subscription and raising it further is an operator choice; (c) treat capacity
as a cost control — it is a rate limit with no fixed cost (D-27d), so lowering it would
throttle, not save; `docs/COSTS.md` says so explicitly.

**Applied to:** `infra/main.bicep` (`foundryCapacity` default + description),
`docs/COSTS.md` (capacity references; Foundry section reframed to compute + per-token
pricing with no projected totals), `docs/RUNBOOK.md` (§1.1 quota-headroom check),
`AGENTS.md` / `README.md` / `CONTRIBUTING.md` (decision count), this entry.

## D-42 — gpt-6-luna first-task procedure: `max_completion_tokens` cap, `reasoning_effort='none'` via DB, never Save the profile form

**Context:** The first live pen-test task (2026-12-30) failed repeatedly for two
gpt-6-luna-specific reasons in ARTEX v0.7.2, both root-caused by direct API-level
curl tests against the Foundry endpoint:

1. **Token cap field.** ARTEX sends the profile's Cap field verbatim; gpt-6-luna
   rejects `max_tokens` with a 400 and requires `max_completion_tokens`. Fixed by
   setting the profile's Cap field to `max_completion_tokens` (a plaintext profile
   setting, safe to edit).
2. **`reasoning_effort` vs function tools.** With `reasoning_effort` empty, every
   gpt-6-luna request carrying function tools returns 400: *"Function tools with
   reasoning_effort are not supported for gpt-6-luna … set reasoning_effort to
   'none'"*. Proven at the API level: tools + `reasoning_effort:"none"` → 200;
   tools + `""` → 400. The agent loop is entirely tool-calling, so an empty value
   fails every task at the first LLM call. **The v0.7.2 UI cannot set `none`:** the
   "Thinking effort" dropdown offers only `Not sent (default) | low | medium | high |
   xhigh | max`, and the deployed binary contains zero `gpt-6-luna` strings (no
   auto-detect — a HEAD-only feature, unreleased). Worse, **any Save on the profile
   form writes the form value back**, resetting `reasoning_effort` to `''` and
   silently re-breaking tool-calling. This was observed live: a UI profile save at
   06:37:09 reset the value and the next task hit the 400 again.

**Decision:** Document the working first-task procedure as RUNBOOK §1.7 (D-42):
(a) profile Cap field = `max_completion_tokens`; (b) `reasoning_effort='none'` is
set **via the database** (`UPDATE llm_profiles SET reasoning_effort = chr(110)||…`
— `chr()` concatenation because `$$`/quote literals are mangled by shell expansion
over ssh) followed by `sudo docker restart artex-artex-1`; (c) **never press Save on
the LLM profile form** while running v0.7.2 against gpt-6-luna — if a save happened,
re-apply (b); (d) scope-approval and the sandbox-egress warning are noted; (e) 429s
mean raise capacity (D-41) or cut concurrency, and a fresh task beats retrying a
failed one. A symptom→cause→fix table closes the section. This is an operational
procedure for the deployed version, not a code change: the repo does not patch the
ARTEX binary, and the durable fix (gpt-6-luna awareness in the profile form) exists
only on unreleased upstream `main`.

**Rejected:** (a) set `reasoning_effort='none'` through the UI — impossible in
v0.7.2; the dropdown has no `none` and no auto-detect; (b) patch the ARTEX binary or
fork upstream for a tooltip/auto-detect — out of scope; the repo runs pinned upstream
images (D-01), and upgrading is an explicit operator decision; (c) set
`reasoning_effort='low'`+ instead of `none` — untested with function tools and the
400 is specific to *any* non-`none` value being sent alongside tools in
`/v1/chat/completions`; `none` is the proven-working value; (d) leave `reasoning_effort`
unset and switch the profile to `/v1/responses` — the engine builds providers for
`/v1/chat/completions` in v0.7.2; changing the wire format is not a config change.

**Applied to:** `docs/RUNBOOK.md` (§1.7, new), `docs/DECISIONS.md` (this entry),
`AGENTS.md` / `README.md` / `CONTRIBUTING.md` (decision count).

## D-43 — Commit `infra/main.json` and point the portal button at the raw URL (supersedes D-30's mechanism)

**Context.** The repository was flipped to public, and the README "Deploy to
Azure" button then failed with: *"There was an error downloading the template
from URI 'https://github.com/stuartsmithkh/artex-azure/releases/download/template/main.json'. Ensure that the template is publicly accessible and that
the publisher has enabled CORS policy on the endpoint…"*. D-30 anticipated
exactly this: its "Known risk / fallback" paragraph noted the portal must follow
the GitHub release-download redirect (302 → signed asset URL) when fetching
anonymously, and that if that fetch ever fails the fallback is to publish the
JSON at a `raw.githubusercontent.com` path and "record a superseding entry if
that fallback is ever needed." **This is that superseding entry.**

**Verified facts** (after the repository went public):
- The `template` release is public, not a draft/prerelease; the `main.json`
  asset exists and a plain **server-side** `curl` of the release URL succeeds
  (302 → 200). So this is **not** an auth or visibility problem.
- The Azure Portal fetches the template **from the visitor's browser**
  (client-side), so the fetch is CORS-enforced. The release-download URL
  302-redirects to a signed `release-assets.githubusercontent.com` blob URL that
  returns **no** `Access-Control-Allow-Origin` header and sets
  `Content-Disposition: attachment`; the browser blocks the cross-origin read.
  That is the CORS error the operator saw.
- `raw.githubusercontent.com` **does** serve `Access-Control-Allow-Origin: *`,
  so a browser fetch from there succeeds.
- `infra/main.json` was **gitignored** (D-30 kept it a disposable build
  artefact), so its raw URL 404'd.
- Why it slipped through: all earlier verification used authenticated,
  **server-side** `gh release download`, which never exercises the browser's
  CORS path. The button had never been clicked in a browser until the flip.

**Decision.**
1. **Commit the compiled template.** `infra/main.json` becomes a **tracked**
   file, regenerated from `infra/main.bicep` and **never hand-edited** — Bicep
   remains the single source of truth. Its `.gitignore` entry is removed and
   replaced with a "do not edit by hand" note.
2. **Point the button at the raw URL.** Both README buttons now encode
   `https://raw.githubusercontent.com/stuartsmithkh/artex-azure/main/infra/main.json`
   (branch `main`, the default branch) — the URL the portal can actually fetch
   cross-origin.
3. **Keep the rolling release asset as provenance.**
   `.github/workflows/publish-template.yml` and `scripts/publish-template.ps1`
   still compile the template and upload it as the `template` release asset
   (`--clobber`), but that asset is now a **record** of what was published, not
   the button's source. The workflow additionally **commits** `infra/main.json`
   back to `main` on every run that changes it, so the raw URL never drifts
   from Bicep.
4. **Drift control.** D-30 rejected committing `main.json` (its option (c))
   citing "build output in git history and a drift risk." That risk is real but
   now mitigated: the workflow regenerates and commits `infra/main.json` from
   the pinned Bicep (v0.49.2) whenever `infra/main.bicep` or
   `infra/cloud-init.yml` changes, so the committed JSON always matches Bicep.
   The trade — one generated file in git history — is accepted because the
   alternative (a release-asset URL) simply does not work with the portal
   button.

**Supersedes:** D-30's *mechanism* (release-asset URL as the button source;
`main.json` gitignored). D-30 still stands on: compiled ARM JSON is required
(remote Bicep unsupported), no secrets / no Azure access in CI, the minimal
two-field form, the honest README scope, and the rolling `template` tag.
D-41's capacity (550) is unaffected.

**Rejected:** (a) keep the release-asset URL and ask portal users to bypass
CORS — CORS is a browser-enforced security boundary, not something a deployer
can or should disable; (b) GitHub Pages for the JSON — a Pages site and build
to maintain for one file git can track; (c) a public companion repo for the
JSON — a second repo to keep in sync (D-30 option (a), still rejected);
(d) an Azure Storage `$web` container — chicken-and-egg for the first deploy
(D-30 option (b), still rejected); (e) hand-editing `infra/main.json` —
forbidden; it is regenerated from Bicep.

**Applied to:** `.gitignore` (un-ignore `infra/main.json` + note),
`README.md` (both button URLs + the D-30/D-43 prose),
`.github/workflows/publish-template.yml` (compile to `infra/main.json`,
commit it back, upload the release for provenance),
`scripts/publish-template.ps1` (compile in place, pin Bicep, upload the
release, report the raw URL), `docs/RUNBOOK.md` §1.6, `AGENTS.md` (the
"`main.json` is never committed" audit line), `CONTRIBUTING.md`,
`docs/ARCHITECTURE.md`, `docs/SECURITY.md`.
