# Task: Implement the ARTEX-on-Azure deployment

## Context

The current working directory is the root of `artex-azure` — a standalone repository
containing the **complete, approved design documentation** for deploying ARTEX (a
self-hosted autonomous penetration-testing platform, https://github.com/BaaRai/ARTEX)
to a single Azure VM. The design is final and approved; the task is to implement the
artefacts it specifies. This folder depends on nothing outside itself: no parent repo,
no sibling checkouts, no vendored ARTEX source.

**Read all of these before writing any code:**
1. `README.md`
2. `docs/ARCHITECTURE.md` — system design, Azure resources, repo layout, VM data layout,
   deployment model, backup design, idempotency rules
3. `docs/DECISIONS.md` — decisions D-01…D-25 with rationale. Implement them; do not
   re-litigate or redesign them.
4. `docs/SECURITY.md` — hardening requirements, container/IMDS isolation, secret-handling
   invariants, accepted risks
5. `docs/RUNBOOK.md` — the operating procedures the scripts must support

The docs are the contract. If implementation reality and the docs disagree, **stop and
flag it** — never silently change the design. Where the docs reference upstream ARTEX
details (compose file structure, env var names, health endpoint, image refs), verify
against the real upstream repo (fetch from GitHub if needed) and reconcile in the docs
only with an explicit flag for review.

## Hard constraints

- **Do not commit anything** (`git commit`) until explicit approval is given.
- **Do not create or modify anything in Azure** — no deployments, no `az group/vm/keyvault/
  storage` calls that touch a subscription. Provisioning and live testing happen later,
  manually and under owner supervision, following `docs/RUNBOOK.md`.
- **No secrets in the repo.** The SSH public key must be a required Bicep parameter
  `sshPublicKey` with **no default** — never in `main.bicepparam`, never committed.
  `AZURE_CLIENT_ID` / `AZURE_TENANT_ID` / `AZURE_SUBSCRIPTION_ID` / `ARTEX_SSH_PUBKEY`
  are GitHub repo *secrets* consumed by workflows — never repo files.
- Operator-side scripts are **PowerShell** (must run under pwsh on Windows/Linux/macOS).
  VM-side scripts are **bash**.
- No Kubernetes, Terraform, Ansible, Bastion, or any Azure service beyond those listed in
  ARCHITECTURE.md → "Azure resources".
- Idempotency is a requirement, not a nice-to-have (ARCHITECTURE.md → "Idempotency and
  repeatability"). Secrets are never regenerated once created.
- **Keep `AGENTS.md` current.** Update its "Current state" section (and any affected pointer)
  in the same change that completes a build step or records a new decision — see `AGENTS.md`
  → "Keeping this file current". A fresh agent must be able to rely on AGENTS.md to know
  exactly where the work stands.

## Build order

1. `infra/main.bicep` + `infra/main.bicepparam` + `infra/cloud-init.yml`
   - All resources per ARCHITECTURE.md → "Azure resources", including the storage-account
     hardening properties (`allowBlobPublicAccess: false`, `minimumTlsVersion: TLS1_2`,
     `allowSharedKeyAccess: false`), a VNet/subnet (D-21), and the **Azure AI Foundry**
     account (`Microsoft.CognitiveServices/accounts`, kind `AIServices`,
     `disableLocalAuth: false`) + project + model deployment with the model
     name/version/format/sku/capacity as bicepparam parameters (D-20, D-27).
   - NSG: closed to the internet with exactly one inbound exception — Azure platform fabric
     `168.63.129.0/24` (D-21) — plus outbound allow-all.
   - Role assignments: VM MI → the custom **Storage Backup Writer** role (upload/read/list,
     **no delete** — define it in Bicep) scoped to the **backup container**; VM MI → *Key Vault
     Secrets User* scoped **per secret** (the six KV secret names, D-20).
   - VM: image reference publisher `Canonical` / offer `0001-com-ubuntu-server-noble` /
     sku `24_04-lts-gen2` (D-25d); **no** `allowExtensionOperations` (image feature, not a VM
     property); SSH public key injected via `osProfile.linuxConfiguration.ssh.publicKeys`
     (WALA), `disablePasswordAuthentication: true`, system-assigned MI, `provisionVMAgent: true`.
   - cloud-init implements every hardening step in SECURITY.md → "VM hardening", including:
     the critical **IMDS/host-agent iptables isolation for Docker bridge subnets**
     (`169.254.169.254` and `168.63.129.16`) — drops scoped to **bridge sources in
     `DOCKER-USER`** so host agent traffic keeps working (D-21), iptables-nft compatible,
     installed as a reusable script **and** as the `artex-imds-isolation` systemd unit that
     re-asserts the drops on every boot (D-17; cloud-init runs only once). Also:
     `daemon.json` with `ipv6: false`, `ip6tables: true` and the daemon-wide `json-file`
     10m×3 log backstop; SSH hardening per SECURITY.md item 2 (incl. `AllowUsers artex`,
     `MaxAuthTries 3`); **`ufw allow 22/tcp` before enabling default-deny inbound** (D-25c),
     **plus `ufw allow from 168.63.129.0/24 to any`** so the host firewall mirrors the NSG
     fabric exception (D-26b), and `DEFAULT_FORWARD_POLICY=ACCEPT` in `/etc/default/ufw` for
     Docker bridge egress (isolation stays enforced by the `DOCKER-USER` drops — D-26f);
     data disk format/mount by UUID.
2. `scripts/deploy-azure.ps1` — `-Action what-if|apply` (default what-if), optional
   `-Subscription`, reads `infra/main.bicepparam`, SSH key from `$env:ARTEX_SSH_PUBKEY` or
   interactive prompt, passed to Bicep via `--parameters` (any temp params file deleted
   immediately).
3. `scripts/setup-secrets.ps1` — generates the three KV secrets (`artex-pg-password`,
   `artex-runner-token`, `artex-secret-key`) **only where absent**, stores them, prints
   each exactly once. It also fetches the Foundry values (D-20): `artex-foundry-key`
   (`az cognitiveservices account keys list` → 0600 temp file → KV, printed once),
   `artex-foundry-endpoint` (from `az cognitiveservices account show`), `artex-foundry-model`
   (from `az cognitiveservices account deployment list`, **filtered to the deployment matching
   `foundryModelName`**). Generation via
   `[System.Security.Cryptography.RandomNumberGenerator]` (≥ 256 bits); **never** pass secret
   values as CLI arguments — use `az keyvault secret set --file` with a 0600 temp file
   (deleted immediately) or stdin (D-19).
4. `scripts/allow-ip.ps1` — resolves the caller's current public IP; creates/removes/
   sweeps the temporary SSH NSG rule (naming convention + creation-time tag per D-04).
   Source address is always `/32`; at the end of every run, print the full list of currently
   open `tmp-ssh-*` rules so leftovers are visible (D-19).
5. `scripts/bootstrap.sh` — the **whole `scripts/` tree** is streamed to the VM as a tarball
   over SSH stdin (never scp'd to `/tmp` — D-19a/D-26c; RUNBOOK §1.3 has the exact command);
   bootstrap runs from the extracted tree (`/srv/artex/src/`) and: clone ARTEX at `-Tag`
   (default: **`v0.7.2`** — leading `v` verified against upstream, D-22), fetch the secrets
   from KV via the VM's managed identity → `/srv/artex/.env` (0600): the three app secrets
   **plus the four Foundry/LLM vars** (`ARTEX_LLM_PROVIDER=openai`, `OPENAI_API_KEY`,
   `ARTEX_LLM_BASE_URL`, `ARTEX_LLM_MODEL`, D-20), write the compose override pinning
   `pgdata` onto the data disk, **install `deploy.sh`/`backup.sh` from the streamed tree into
   `/srv/artex/` (chowned to `artex`, refreshing any existing copy on every run — D-26c)** +
   nightly cron, `docker compose up -d`.
6. `scripts/deploy.sh` — idempotent: verify the IMDS iptables drops are present (fail loudly
   if not — D-17) → `git fetch --tags` → checkout tag (accepts an optional commit SHA for
   hard pinning, D-22) → **read `scripts/pins.txt`; pull GHCR images by digest and refuse to
   deploy any tag with no pin entry (fail loudly — D-26a)** → `up -d` → loopback
   health-check; refuses to run before bootstrap and prints instructions if so. The
   **installed** `/srv/artex/deploy.sh` copy is what `az vm run-command` and day-to-day
   updates execute — never a streamed repo copy (D-26c).
   Also create `scripts/pins.txt` with the digest pin(s) for the default tag (resolve via
   `docker buildx imagetools inspect` during verification; if the registry is unreachable
   offline, leave a clearly-marked placeholder and flag it for operator resolution before
   first apply).
7. `scripts/backup.sh` — `pg_dump -Fc` + tar of `data/` (excluding live `pgdata`) **and
   `keys/`** → upload to blob via managed identity (`az storage blob upload --auth-mode
   login`) → verify (HTTP 200 + size) → delete local staging. **No blob deletion** — the MI
   role has no delete permission (D-16); expiry is the container lifecycle policy. On
   failure: write `/srv/artex/backups/backup.failed`, keep staging, exit non-zero; the
   marker is cleared on the next success.
8. Re-verify every command and path in `docs/RUNBOOK.md` against what was built. Fix
   drift in the runbook only by flagging it for review first.
9. Optional layer — **only after owner confirmation**: `scripts/setup-github.ps1` (derives repo
   slug from git remote/`gh` or `-Repo owner/name`; Entra app + OIDC federated credential
   for environment `production`; sets the four repo secrets; no client secret) and
   `.github/workflows/infra.yml` + `deploy.yml` (manual `workflow_dispatch` only, OIDC,
   `sshPublicKey` secret passed to Bicep as a parameter). **Both jobs run in the
   `production` GitHub environment with required reviewers** (D-23) — the workflows must
   declare `environment: production`, and `setup-github.ps1` reminds the operator to
   configure reviewers if missing. Least-privilege requirements (D-19): role scoped to the
   **resource group** by default (`-ForceSubscriptionScope` to override); every `uses:`
   pinned to a full commit SHA; minimal top-level `permissions:` blocks
   (`contents: read`, `id-token: write`).

## Verification (local only — no Azure calls)

- `az bicep build --file infra/main.bicep` succeeds; `main.bicepparam` compiles against it.
- Every `.ps1` parses under pwsh (AST parse or PSScriptAnalyzer if available).
- Every `.sh` passes `bash -n` and `shellcheck` (if available).
- `cloud-init.yml` is valid YAML; every cross-reference between docs and files is
  consistent (paths, script names, resource names, VM-side locations).
- Grep audit: no secret values anywhere; `sshPublicKey` has no default in bicep/param
  files; no reference to any path outside this repository.
- Consistency audit after D-16…D-26: no lingering "Blob Data Contributor" (outside
  `docs/DECISIONS.md`, whose D-08/D-11 entries are historical record and whitelisted),
  script-side "rotation", `scp … /tmp/`, `pg_restore … /tmp/`, `--value "<new>"` in the
  RUNBOOK, **pinning-usage** references to `0.7.2` without the `v` prefix (image refs
  `:0.7.2`, `-Tag 0.7.2` — historical prose like "verified against upstream 0.7.2" is
  legitimate and not flagged, and neither is this audit description or D-26(g)), or
  `curlimages/curl:latest` references in docs or
  scripts; the custom role definition in Bicep contains no delete action; `deploy.sh`
  contains the IMDS drop verification **and the pins.txt digest check**; the NSG contains the
  fabric exception and nothing else inbound; cloud-init contains **both** ufw allowances
  (`22/tcp` + fabric range) and `DEFAULT_FORWARD_POLICY=ACCEPT`; `scripts/pins.txt` exists
  with an entry for the default tag; both workflows declare `environment: production`.
- Foundry layer compiles: `main.bicepparam` sets `foundryModelName`/`foundryModelVersion`/
  `foundryModelFormat`/`foundrySku`/`foundryCapacity`; no Foundry secret value appears
  anywhere in the repo.

## Deliverable

The implemented working tree (**uncommitted**), a per-file summary of what each artefact
does, the verification output, and an explicit list of anything needing owner input (e.g.
the ARTEX tag to pin, region/subscription confirmation, **the Foundry model name/version —
default `gpt-6-luna` @ `2026-09-22` (D-27) must be verified available in the target region,
together with `DataZoneStandard` quota headroom**).
Then **stop** — provisioning happens later, per `docs/RUNBOOK.md`.