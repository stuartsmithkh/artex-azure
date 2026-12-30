# Architecture

## Purpose

Deploy [ARTEX](https://github.com/BaaRai/ARTEX) (self-hosted autonomous penetration-testing
platform) on a single Azure VM: Bicep-provisioned infrastructure, cloud-init-hardened OS,
Docker Compose runtime using ARTEX's official compose files, persistent state on a separate
data disk, secrets in Key Vault, nightly logical backups to blob storage, and an **Azure AI
Foundry** account (hub + project + model deployment) as the LLM backend — consumed by ARTEX
through its OpenAI-compatible endpoint (D-20).

This repository is **standalone**: it depends on nothing outside itself except the upstream
ARTEX GitHub repository and GHCR images. No ARTEX source is vendored; no sibling folders,
checkouts or parent repositories are assumed.

## Design principles

- **One VM, minimal surface.** No Kubernetes, Terraform, Ansible, Bastion, or extra Azure
  services. Everything runs in one resource group on one VM with two disks.
- **Ship closed.** The NSG is closed to the internet; its single inbound exception is the
  Azure platform fabric range (required for the VM agent and run-command deploys — D-21).
  The ARTEX console is never exposed; access is an SSH tunnel to a loopback bind. SSH itself
  is opened on demand per operator IP.
- **Secrets in Key Vault, read by managed identity.** No SAS tokens, no secrets in the repo,
  in GitHub, or in CI logs. Backup blobs do contain the app keys (`keys/`) — an unavoidable
  consequence of making the database restorable (accepted risk, SECURITY.md / D-24).
- **Data outlives the VM.** All persistent state lives on a separate data disk that survives
  VM rebuilds.
- **Idempotent everywhere.** Bicep re-applies are no-ops; scripts skip completed work; secrets
  are never regenerated once created.
- **Local-first.** Every action works from a laptop with the `az` CLI. The only GitHub
  Actions workflow publishes the compiled portal template; there is deliberately **no CI
  deployment path** (D-33).

## Azure resources

Single resource group. Top-level resources are tagged `project=artex`, `managed-by=bicep`;
ARM child resources (subnets, NSG rules, containers, lifecycle policies, Foundry
projects/deployments) and role assignments carry no tags — ARM does not propagate parent
tags to them.

| Resource | Spec |
|---|---|
| Resource group | created on first deploy |
| VNet / subnet | `10.0.0.0/16` / `10.0.0.0/24`, NSG attached (D-21) |
| VM | `Standard_D4s_v5` (4 vCPU / 16 GB), Ubuntu 24.04 LTS gen2 (publisher `Canonical`, offer `ubuntu-24_04-lts`, sku `server`, version pinned to `24.04.202612220` in bicepparam — **D-32**; the `0001-com-ubuntu-server-noble` / `24_04-lts-gen2` pair assumed by D-12/D-25d does not exist in the Marketplace catalog), SSH key injected by the platform via osProfile (no password auth), **system-assigned managed identity**. Extension operations (`az vm run-command`) are an **image feature**, not a VM property — nothing to set (D-25d) |
| OS disk | 128 GB `StandardSSD_LRS`, platform-managed at-rest encryption |
| Data disk | 256 GB `Premium_LRS`, mounted `/srv/artex` by UUID in fstab, growable online |
| Public IP | Static, Standard SKU (Standard supports static only; retained across stop/start — D-35, superseding D-05's dynamic premise) |
| NIC | single IP, no IP forwarding |
| NSG | closed to the internet; one inbound exception: Azure platform fabric `168.63.129.0/24` (wire server / VM agent / run-command — D-21; mirrored by ufw on the host — D-26b); outbound allow-all (GHCR, github.com, LLM APIs incl. Foundry, apt, scan traffic, Key Vault + blob endpoints) |
| Key Vault | Standard, RBAC authorization, purge protection, 90-day soft delete; secrets `artex-pg-password`, `artex-runner-token`, `artex-secret-key`, `artex-foundry-key`, `artex-foundry-endpoint`, `artex-foundry-model` (values written by `setup-secrets.ps1`, never by Bicep) |
| Storage account | Standard_LRS, `allowBlobPublicAccess: false`, `minimumTlsVersion: TLS1_2`, `allowSharedKeyAccess: false` (forces managed-identity access — shared keys cannot exist), blob container `artex-backups`, lifecycle policy expires blobs after 14 days |
| **Azure AI Foundry** | `Microsoft.CognitiveServices/accounts` (kind `AIServices`, account SKU `S0` — the only SKU this account type offers) + project `artex` + model deployment named after the model (default `gpt-6-luna` @ `2026-09-22`, format `OpenAI`, `DataZoneStandard` — EU data zone processing, capacity `550` = 550k TPM per D-41; the original `50` was exhausted within seconds of the first live task). Model availability and quota are region-dependent — verify before apply (D-20, D-27, D-41) |
| Role assignments | VM MI → custom *Storage Backup Writer* role (upload/read/list blobs, **no delete**) scoped to the **backup container** (declared in Bicep); VM MI → *Key Vault Secrets User* scoped **per secret** (the six values above; declared in `setup-secrets.ps1`, because a secret-scoped assignment cannot resolve before the secret exists — D-31). The custom role **definition** is subscription-scoped and is created idempotently by `deploy-azure.ps1` (D-31) |

## VM data disk layout

```
/srv/artex/
├── app/        # ARTEX clone @ pinned tag from github.com/BaaRai/ARTEX (compose files, skills/)
├── data/       # ARTEX runtime data: traffic index, tasks, transcripts   [bind mount]
├── keys/       # jwt.key, secret.key — losing these loses encrypted secrets [bind mount]
├── overrides/  # compose override pinning the pgdata volume onto the data disk
├── deploy.sh   # VM-side update script, installed by bootstrap
├── backup.sh   # VM-side nightly backup script (cron), installed by bootstrap
├── backups/    # staging for backup.sh — empty after a successful run
├── artex.conf  # deployment resource names for backup.sh (D-28/D-29), written by bootstrap
└── .env        # materialised from Key Vault at bootstrap (0600, artex user):
                #   the three app secrets + the four Azure AI Foundry / LLM
                #   vars (D-20). Source of truth is KV — re-derivable, safe to delete
```

Postgres data lives in the `pgdata` named volume, bind-mounted to `/srv/artex/data/pgdata`
via a compose override, so **all** persistent state is on the data disk and independent of the
OS disk.

## Repository layout

```
artex-azure/
├── .gitignore                   # blocks .env files + temp deploy artefacts from staging
├── .gitattributes               # *.sh/pins.txt forced LF (never CRLF-streamed to the VM)
├── README.md                    # public face: what this is, quick start, "Deploy to Azure" button
├── AGENTS.md                    # current state, hard constraints, verification, update plan
├── infra/
│   ├── main.bicep               # all resources + orchestration (VM, MI, KV, storage,
│   │                            #   Foundry account/project/deployment, role
│   │                            #   assignments, VNet/NSG, disks)
│   ├── main.bicepparam          # region, prefix, VM size, disk sizes, image ref,
│   │                            #   Foundry model/version/format/sku/capacity
│   │                            #   (no SSH key — a deploy-time Bicep parameter, never committed)
│   ├── main.json                # GENERATED ARM template (az bicep build; never hand-edited).
│   │                            #   Committed + served via raw.githubusercontent.com so the
│   │                            #   portal button can fetch it (D-43); CI regenerates it
│   └── cloud-init.yml           # VM provisioning + hardening (loaded via loadTextContent)
├── scripts/
│   ├── deploy-azure.ps1         # LOCAL: provision/update infra with az CLI
│   │                            #   (-Action what-if|apply); the GitHub-free path
│   ├── setup-secrets.ps1        # LOCAL, ONE-TIME: generate + store the three ARTEX secrets
│   │                            #   + fetch the Foundry key/endpoint/model into Key Vault
│   │                            #   (idempotent; never regenerates)
│   ├── allow-ip.ps1             # LOCAL: add/remove temporary SSH NSG rule for the
│   │                            #   caller's current public IP
│   ├── publish-template.ps1     # LOCAL (D-30, D-43, optional): pin Bicep, compile main.bicep
│   │                            #   -> infra/main.json in place, upload the rolling 'template'
│   │                            #   release asset (provenance), print the commit step — the
│   │                            #   human path for the README "Deploy to Azure" button
│   ├── bootstrap.sh             # ONCE, ON the VM (runs from the streamed scripts tree,
│   │                            #   D-26c): clone ARTEX @ tag, fetch secrets from KV via
│   │                            #   managed identity -> /srv/artex/.env, install
│   │                            #   deploy.sh/backup.sh + cron, compose up
│   ├── deploy.sh                # IDEMPOTENT, ON the VM (installed copy is the exec target):
│   │                            #   checkout <tag>, pull by digest (pins.txt), compose up,
│   │                            #   health-check; refuses to run before bootstrap
│   ├── backup.sh                # ON the VM (cron): pg_dump + tar data/keys -> blob via MI,
│   │                            #   upload + verify; expiry via lifecycle policy (no delete role)
│   └── pins.txt                 # image@tag -> sha256 digest pins (D-26a); deploy.sh pulls by
│                                #   digest and refuses unpinned tags
├── .github/workflows/
│   └── publish-template.yml     # THE ONLY WRITE WORKFLOW (D-30, D-33, D-43): push to main
│                                #   touching main.bicep or cloud-init.yml -> az bicep build
│                                #   -> commit infra/main.json back to main (the README "Deploy
│                                #   to Azure" button source via raw URL) + upload the rolling
│                                #   'template' release asset (provenance). No Azure access,
│                                #   no OIDC, no repo secrets — contents: write only. There is
│                                #   deliberately no deployment workflow.
└── docs/
    ├── ARCHITECTURE.md          # this document
    ├── DECISIONS.md             # decision log
    ├── SECURITY.md              # hardening, isolation, secret handling, risks
    └── RUNBOOK.md               # operating procedures
```

## Standalone repository principle

- **Bootstrap** (`bootstrap.sh`, on the VM): runs from the streamed `scripts/` tree
  (tarball over SSH stdin — D-26c) and does
  `git clone --depth 1 --branch <tag> https://github.com/BaaRai/ARTEX.git /srv/artex/app`.
  The pinned tag comes from the operator's `-Tag` parameter (default: last verified release —
  **`v0.7.2`**; upstream tags carry the `v` prefix, D-22). For maximum pinning, deploy
  records/uses the commit SHA and pulls GHCR images **by digest** (`scripts/pins.txt` —
  D-22/D-26a).
- **Deploy** (`deploy.sh` — the **installed** `/srv/artex/deploy.sh` copy, invoked on the VM
  or via `az vm run-command`; never a streamed repo copy — D-26c): `git fetch --tags` +
  `git checkout <tag>`, then GHCR images **pulled by digest** from `scripts/pins.txt`
  (unpinned tags refused) and re-tagged locally, then `up -d` using ARTEX's own
  `docker-compose.ghcr.yml` **alone** plus the bootstrap-written `overrides/pgdata-path.yml`
  (the two upstream compose files are alternatives, not base+overlay — D-29).
- The clone supplies the compose file and the `skills/` tree bind-mounted into the panel
  container (the Dockerfile bakes the same skills; D-29); images come from `ghcr.io`.
  Nothing from ARTEX is copied into this repo.
- Network prerequisites (covered by the NSG's outbound allow-all): the VM must reach
  `github.com`, `ghcr.io`, LLM API endpoints, and the Key Vault / storage endpoints.
- **Version pin lives in two places:** the `-Tag` default in `bootstrap.sh`/`deploy.sh`, and
  `scripts/pins.txt` (tag → digest, D-26a). There is no CI workflow to keep in step (D-33).
  Bumping ARTEX = resolve the new digest → update both places → deploy with the new tag.
- **Portable by construction:** this folder can be cloned, copied, or moved anywhere.
  Nothing references a parent folder, sibling checkout, or any absolute local path
  (the only absolute paths in the system are VM-side, under `/srv/artex`). External
  requirements are CLI tools only: `pwsh`, `az`, `ssh`, and `bash`/`tar` for bootstrap.
  (`gh` is needed only to publish the portal template by hand via
  `scripts/publish-template.ps1`; CI does that automatically.)

## Deployment model

**Two paths, both operator-initiated, and no CI deployment (D-33):** the local CLI, or the
"Deploy to Azure" portal button — which runs this same template, then hands back to the CLI
for secrets and bootstrap.

| Action | Command |
|---|---|
| Provision / update infra | `scripts/deploy-azure.ps1 [-Action what-if\|apply]`, or the portal button (same template) |
| App update | `az vm run-command invoke … "sudo /srv/artex/deploy.sh <tag>"` (installed copy — D-26c), or SSH + the same |
| SSH access | `scripts/allow-ip.ps1` |
| Secrets | `scripts/setup-secrets.ps1` |
| Backups | VM cron (`backup.sh`, MI auth) — unattended once bootstrapped |
| Publish template | `.github/workflows/publish-template.yml` — commits `infra/main.json` + uploads the release asset (D-30, D-43) |

`deploy-azure.ps1`: `-Action what-if|apply` (default `what-if`), optional `-Subscription`,
reads `infra/main.bicepparam`; SSH public key from `$env:ARTEX_SSH_PUBKEY` or prompt — passed
to Bicep as the `sshPublicKey` **parameter** at deploy time, never written to
`main.bicepparam` and never committed.

### Secret and identifier handling

| Value | Where it lives | Never in |
|---|---|---|
| App secrets (`artex-pg-password`, `artex-runner-token`, `artex-secret-key`) | Azure Key Vault; VM MI reads at bootstrap; one copy in the operator's password manager | repo, GitHub, CI logs |
| Foundry account key (`artex-foundry-key`) | Azure Key Vault; fetched once by `setup-secrets.ps1`; VM MI reads at bootstrap | repo, GitHub, CI logs, Bicep |
| Foundry endpoint + model (`artex-foundry-endpoint`, `artex-foundry-model`) | Azure Key Vault (non-secret config, kept in KV so bootstrap needs no extra args) | repo, GitHub, CI logs, Bicep |
| SSH public key | deploy-time Bicep parameter: `$env:ARTEX_SSH_PUBKEY` or an interactive prompt | the repo, `main.bicepparam` |
| SSH private key | operator's machine / password manager only | anywhere on Azure or in CI |
| LLM API keys | Azure AI Foundry account key in KV → `.env`; or added/rotated in the ARTEX UI (encrypted in Postgres) | repo, CI |

Nothing above is ever committed. `main.bicepparam` holds only non-sensitive configuration
(region, prefix, sizes, image ref).

App deploys use `az vm run-command` (VM-agent-initiated outbound connection), so **no inbound
path is ever required** — this works against the ship-closed NSG. **No secrets flow through
GitHub at all:** there are no Azure repo secrets, no OIDC identity, and no CI deploy path
(D-33). The only write workflow, `publish-template.yml`, never touches Azure — it compiles
Bicep offline, commits the result back to the repo, and uploads a release asset. `deploy.sh`
needs no secrets either.

### CI least privilege

There is one workflow, and it holds the minimum:

- `publish-template.yml` declares `permissions: contents: write` and **nothing else** — no
  `id-token: write`, so it cannot assume any Azure identity (D-33).
- It performs no Azure login and reads no repo secrets. `az bicep build` is offline
  compilation.
- It cannot reach the VM, Key Vault, or storage. Its only capabilities — committing the
  compiled `infra/main.json` back to this repo and publishing it as a release asset — both
  fall within `contents: write` and nothing more.

D-23's environment approval gate has **no remaining subject**: it existed to gate a
`workflow_dispatch` that could reach the VM via run-command, and no such workflow exists.

## LLM backend — Azure AI Foundry (D-20)

ARTEX has no native Azure provider. It is configured for **generic OpenAI-compatible
endpoints**, and Azure AI Foundry exposes exactly that surface. No ARTEX fork, no proxy:

```
ARTEX panel/runner ──HTTPS──▶ https://<foundry-account>.services.ai.azure.com/openai/v1
                              (Bearer = Foundry account key, model = deployment name)
```

- **Bicep provisions** the account (`Microsoft.CognitiveServices/accounts`, kind `AIServices`,
  `disableLocalAuth: false` because ARTEX sends a static Bearer key and cannot refresh Entra
  tokens), the project, and the model deployment. Deployment name == the `model` value ARTEX
  sends. Entra ID / managed identity is **control-plane only** here — it cannot authenticate the
  model call (D-34).
- **Key Vault holds** the account key (`artex-foundry-key`) plus the non-secret endpoint and
  model name (`artex-foundry-endpoint`, `artex-foundry-model`), so `bootstrap.sh` needs no
  extra arguments.
- **`bootstrap.sh` writes four vars** into `/srv/artex/.env`: `ARTEX_LLM_PROVIDER=openai`,
  `OPENAI_API_KEY`, `ARTEX_LLM_BASE_URL`, `ARTEX_LLM_MODEL`. Alternative: leave them empty and
  create the provider profile in the ARTEX UI (encrypted in Postgres via `keys/secret.key`) —
  more secure at rest, manual per environment; documented as a later hardening option.
- **Model choice is a parameter** (`foundryModelName` / `foundryModelVersion` /
  `foundryModelFormat` / `foundrySku` / `foundryCapacity` in `main.bicepparam`; default
  `gpt-6-luna` @ `2026-09-22`, format `OpenAI`, `DataZoneStandard`, capacity `550` = 550k TPM
  — D-27 mechanism, D-41 default). Availability and quota are region-dependent — verify with
  `az cognitiveservices model list --location <region> -o table` and
  `az cognitiveservices usage list --location <region> -o table` before apply.
- **Data flow:** prompts and target-derived data go to the Azure-managed Foundry endpoint;
  Azure does not train on your data. Egress is panel→internet, already covered by the NSG
  outbound allow-all; no `ARTEX_LLM_PRIVATE_ENDPOINTS` needed for the public endpoint.
- **Cost guardrails:** deployment capacity caps tokens/minute — a *rate* bound, not a spend
  ceiling (D-27(d)); ARTEX task budgets (`ARTEX_TASK_BUDGET_USD` etc.) get a sane default in
  `.env`.

## Backup design

Nightly logical backups pushed to blob storage **by the VM's managed identity** — no SAS token
exists anywhere in the system.

- **What:** `pg_dump -Fc` of the database + a compressed tar of `data/` (excluding the live
  `pgdata` directory, which the dump covers) **and `keys/`** — `keys/secret.key` is mandatory;
  without it the dump's encrypted secrets are unrecoverable. **Consequence:** backup blobs
  therefore contain the app keys and the full database dump (accepted risk, SECURITY.md / D-24);
  `.env` is *not* included.
- **Where:** blob container `artex-backups`, one `artex-db/<ts>/` prefix per night (`<ts>` =
  UTC run timestamp), uploaded with `az storage blob upload --auth-mode login` and verified
  (HTTP 200 + size) before the local staging copy is deleted. The `artex-db/` top level is
  the lifecycle policy's `prefixMatch` — change one and you must change the other, or backups
  silently stop expiring. The VM MI's storage role is a **custom "Storage Backup Writer"**
  (write/read/list, **no delete**), so a compromised VM cannot destroy its own backups — only
  the 14-day lifecycle policy and an operator can delete blobs.
- **Rotation:** blobs older than 14 days deleted by the container lifecycle policy (the script
  no longer deletes — its role cannot); a failed upload writes `backup.failed` and leaves
  staging intact. **Detection is manual**: there is no alerting service in scope, so a failed
  backup is only noticed when someone SSHes in and checks (accepted risk, SECURITY.md).
- **Not backed up:** `.env` — it lives in Key Vault and is re-materialised at bootstrap.
- **Consistency:** logical backups are **not crash-consistent** — the dump is online but the
  `data/` tar is not point-in-time-aligned with it (accepted risk, D-24).
- **Cost:** Hot LRS ≈ $0.0184/GB-month in Sweden Central; with rotation expect ~$0.10–1/month.
- **Restore:** step-by-step procedure in [RUNBOOK.md](RUNBOOK.md).

## Idempotency and repeatability

- **Infra:** Bicep is declarative; `what-if` before every apply; unchanged re-runs are no-ops.
- **App:** `deploy.sh` is idempotent (fetch tag, pull, up, health-check). Re-running never
  regenerates secrets; `bootstrap.sh` **rewrites** `.env` from KV on every run (the values are
  unchanged unless a secret was rotated — KV values are never regenerated). `deploy.sh`
  itself only edits `ARTEX_IMAGE_TAG` in `.env`; it does not re-read KV.
- **Secrets:** `setup-secrets.ps1` skips secrets that already exist; KV soft-delete and purge
  protection guard against accidents.
- **Backups:** `backup.sh` is idempotent (staging cleaned, upload verified, failure marker
  cleared on success). Expiry is the container lifecycle policy's job — the MI role has no
  delete. Storage account, container, and role assignments are declarative in Bicep.
- **VM rebuild:** re-run deploy, reattach/copy the data disk, re-run bootstrap → the stack
  returns with identical data and keys.