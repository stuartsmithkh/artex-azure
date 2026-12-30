# AGENTS.md — ARTEX on Azure

Guidance for AI coding agents (and humans) working in this repository. **Read this first,
then the docs it points to.** This file is a living quick-reference — see
[Keeping this file current](#keeping-this-file-current-the-update-plan).

## What this is

**artex-azure** deploys [ARTEX](https://github.com/BaaRai/ARTEX), a self-hosted autonomous
penetration-testing platform, to a **single Azure VM**. It provisions the VM, Key Vault,
backup storage, a locked-down NSG, and an **Azure AI Foundry** LLM account with **Bicep**,
runs the app under **Docker Compose**, and is reachable only through an SSH tunnel. No
Kubernetes, no Terraform, no Ansible, no Bastion.

It depends on nothing outside itself: no parent repo, no sibling checkouts, no vendored
ARTEX source.

## Current state

The design is complete and the implementation is complete for a first manual deployment.
Every artefact below exists and passes the checks in [Verification](#verification).

### Infrastructure (`infra/`)

- **`main.bicep`** — the full resource stack: VM (Standard_D4s_v5, Ubuntu 24.04 gen2,
  system-assigned MI, WALA SSH, data disk), NSG (closed by default + Azure-fabric
  exception, D-21), VNet/subnet, Key Vault (RBAC, purge protection, 90-day soft delete),
  Storage + `artex-backups` container + 14-day lifecycle policy, the container-scoped
  *Storage Backup Writer* role assignment (no delete, D-16), and the Azure AI Foundry
  account/project/deployment (D-20, D-27). The three globally-scoped names
  (storage/Key Vault/Foundry) derive from `resourceSuffix`, not a hash (D-28).
  **17 resources**, compiled cleanly. Two least-privilege pieces deliberately live in the
  operator scripts rather than here — see D-31.
- **`main.bicepparam`** — non-secret defaults only. `sshPublicKey` is deliberately absent
  (D-06); `resourceSuffix` and `sshPublicKey` are the only required parameters. The VM image
  is `Canonical:ubuntu-24_04-lts:server`, version **pinned** to `24.04.202612220` (D-32 — the
  `0001-com-ubuntu-server-noble` / `24_04-lts-gen2` pair in D-12/D-25d does not exist in the
  Marketplace catalog and would fail VM creation). Bump the version deliberately, never
  `latest`.
- **`cloud-init.yml`** — VM first-boot hardening implementing every item in
  `docs/SECURITY.md` → "VM hardening": IMDS/host-agent isolation as a script plus the
  `artex-imds-isolation` systemd unit (D-17), ordered ufw allowances, SSH hardening,
  `daemon.json`, sysctl, and data-disk format/mount by UUID. Embedded verbatim into the
  template via `loadTextContent()` — **it is a template input**, so changing it changes
  the compiled ARM.

### Operator scripts (`scripts/`, PowerShell)

- **`deploy-azure.ps1`** — infra wrapper. `-Action what-if|apply` (default `what-if`),
  optional `-Subscription`/`-ResourceGroup`. Creates the resource group idempotently,
  creates the custom role definition idempotently (D-31), reads non-secret defaults from
  `main.bicepparam`, validates `resourceSuffix` case-sensitively (D-28), and folds the SSH
  key from `$env:ARTEX_SSH_PUBKEY` or a prompt into a **temp** `.bicepparam` that is
  deleted in a `finally` block (gitignored via `.deploy-*`).
- **`setup-secrets.ps1`** — one-time secret bootstrap. Discovers the KV and Foundry
  accounts by resource type in the RG, self-grants the caller *Key Vault Secrets Officer*
  on the vault (D-37), generates the three app secrets **only where
  absent** (≥256-bit `RandomNumberGenerator` — never `Get-Random`, never
  regenerated; base64url, except `artex-secret-key` which is hex because the app's
  decoder rejects unpadded base64url — D-38), fetches the Foundry key/endpoint/model (D-20),
  then grants the VM MI *Key Vault Secrets User* **per secret** via ARM REST (D-20, D-31,
  D-37). Values go to a 0600 temp file and
  are pushed via `az keyvault secret set --file`, never as CLI args (D-19b). New values
  are printed once.
- **`allow-ip.ps1`** — temporary SSH access (D-04/D-19d, D-40). Resolves the caller's public
  IPv4 (or `-IpAddress` for a named source), creates/refreshes an inbound `tmp-ssh-<ip>` NSG
  rule for TCP/22 from `<ip>/32` at the lowest free priority >= 300 (priorities are scanned
  at create time, never assumed — D-40), `-Remove` deletes it, and every auto-detect run
  sweeps stale `tmp-ssh-*` rules — so with multiple operators, always use `-IpAddress`
  (it skips the sweep). NSG rules support no tags, so the creation-time marker lives in
  `--description`.
- **`publish-template.ps1`** — human path for the portal button (D-30, D-43): pins Bicep to
  **v0.49.2**, compiles `main.bicep` → `infra/main.json` **in place** (the committed file
  the button fetches), uploads it as the rolling `template` release asset (provenance),
  then prints the commit-and-push step — the release asset alone is not what the button
  reads.

### VM scripts (`scripts/`, bash)

- **`bootstrap.sh`** — first-run setup, run once on the VM from the streamed scripts tree:
  validates `-Suffix`/`-Tag`, creates the `/srv/artex` layout, clones/refreshes ARTEX,
  reads the six KV secrets via the VM MI into `.env` (0600), writes `artex.conf` and the
  pgdata-path override, installs `deploy.sh`/`backup.sh`/`pins.txt` (refreshed every run,
  D-26c), installs the nightly 03:30 backup cron, and brings the stack up.
- **`deploy.sh`** — idempotent update. Refuses to run before bootstrap, verifies the
  DOCKER-USER IMDS drops (D-17), fetches/checks out the tag or commit SHA (D-22), refuses
  any tag without a `pins.txt` entry, pulls by digest and re-tags locally, updates
  `ARTEX_IMAGE_TAG` in `.env`, `up -d` via the validated invocation (D-29), and
  loopback health-checks.
- **`backup.sh`** — nightly backup: `pg_dump -Fc` via `compose exec` (no password in
  argv, D-19b) plus tars of `data/` (excluding live `pgdata`) and `keys/` → three blobs
  under `artex-db/<ts>/` via `--auth-mode login` → size-verified → staging deleted.
  Failure writes `backups/backup.failed` and keeps staging. **No blob deletion** (D-16).
  The `artex-db/` prefix must stay in step with the lifecycle policy's `prefixMatch`.
- **`pins.txt`** — the four `ghcr.io/baarai/*` **v0.7.2** image digests, the only source
  of digests on the VM (D-26a), plus the resolved source commit SHA in the optional third
  column (D-36, backfilled 2026-12-30 — `deploy.sh` now verifies the checkout against it).

### Other

- **`.gitattributes`** — forces `*.sh` and `pins.txt` to LF so a CRLF checkout can never
  be streamed to the Linux VM.
- **`.github/workflows/publish-template.yml`** — the CI path for the portal button (D-30,
  D-43): on push to `main` touching `infra/main.bicep` **or** `infra/cloud-init.yml`, plus
  manual dispatch, it pins Bicep to **v0.49.2** (`az bicep install --version v0.49.2` — the
  `v` prefix is required; without it the install 404s — so the compiler stamp and
  templateHash are reproducible), runs `az bicep build` → `infra/main.json`, **commits that
  file back to `main`** (the portal button's source via raw.githubusercontent.com — release
  assets lack the CORS headers the browser fetch needs, D-43), and uploads it as the rolling
  `template` release asset (provenance). No Azure login, no OIDC, no repo
  secrets — only `contents: write`.
  **This is the only workflow with write access, and that is final** (**D-33**, not
  "deferred"). There is deliberately **no deployment CI**: no `infra.yml`, no `deploy.yml`,
  no `scripts/setup-github.ps1`, no Entra app, no OIDC federated credential, no Azure repo
  secrets. D-10 anticipated "the local path must be proven first"; it now is, and the CI
  convenience was declined as a standing credential surface for a single-VM repo. Deployment
  is the CLI (`deploy-azure.ps1`) or the portal button. D-23's approval gate has no
  remaining subject. `docs/RUNBOOK.md` §1.5 records this.
- **`.github/workflows/lint.yml`** — lint-only CI (D-39): `az bicep lint` on `main.bicep`
  (Bicep pinned to **v0.49.2**, same pin as publish-template.yml) plus PSScriptAnalyzer on
  `scripts/` (fails on **Error** severity only — the Warning
  findings are deliberate, reviewed choices). `contents: read`, no Azure login. **Not a
  deploy workflow; D-33 is unaffected.**
- **`SECURITY.md`** (repo root) — the vulnerability-disclosure policy (D-39). Distinct from
  `docs/SECURITY.md`, which is the hardening contract for the deployed system.
- **`CONTRIBUTING.md`** (repo root) — read order, hard rules, and the offline verification
  suite for contributors (D-39).
- **Never add a deploy workflow** without a new D-entry superseding D-33 and owner approval.

## Read first

The docs are the contract. In order:

1. `README.md` — the public face and quick start.
2. `docs/ARCHITECTURE.md` — system design, Azure resources, VM data layout, deployment and
   backup model, idempotency rules.
3. `docs/DECISIONS.md` — decisions **D-01…D-43** with rationale. **Implement them; do not
   re-litigate or redesign them.**
4. `docs/SECURITY.md` — hardening, container/IMDS isolation, secret-handling invariants,
   accepted-risk register.
5. `docs/RUNBOOK.md` — the operating procedures the scripts must support.

Non-normative reference: `docs/COSTS.md` — estimated Azure cost of the default configuration.
It is derived from the default parameter values in `infra/main.bicep`, so **if you change a
default (VM size, disk sizes, Foundry SKU/capacity), update `docs/COSTS.md` in the same change.**
Its figures are estimates from the public Azure Retail Prices API, not quotes.

If implementation reality and the docs disagree, **stop and flag it** — never silently
change the design. Where the docs reference upstream ARTEX details (compose structure, env
var names, image refs), verify against the real upstream repo and reconcile in the docs
only with an explicit flag for review.

## Hard constraints

- **No secrets in the repo.** `sshPublicKey` is a required Bicep parameter with **no
  default** — never in `main.bicepparam`, never committed. Secret values never appear as
  CLI arguments (D-19b); they travel through 0600 temp files or stdin. The CI identifiers
  (`AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, `ARTEX_SSH_PUBKEY`) are
  GitHub repo *secrets*, never files. Only non-sensitive config (region, sizes) is
  committed.
- **Operator-side scripts are PowerShell** (must run under `pwsh` on Windows/Linux/macOS);
  VM-side scripts are **bash**.
- No Kubernetes, Terraform, Ansible, Bastion, or any Azure service beyond those listed in
  `docs/ARCHITECTURE.md` → "Azure resources".
- **Idempotency is a requirement**, not a nice-to-have. Every script must be safe to
  re-run. Secrets are never regenerated once created.
- **Deployment-affecting changes must be re-verified offline** before they are considered
  done — see below. The first real deployment against a live Azure subscription was run on
  2026-12-30 and succeeded (17 resources, `provisioningState: Succeeded`); it surfaced five
  template bugs that are fixed in the tree. Further deployment-affecting changes still get
  the offline verification below, and any change to `infra/main.bicep` should be re-proven
  with `what-if` before `apply`.

## Pinned decisions

`docs/DECISIONS.md` is the decision log (**D-01…D-43**); every non-obvious choice has its
rationale there. Record new choices as **new** entries (D-44, …). Never rewrite a past
entry's rationale — a correction gets a new entry that supersedes it, so the trail stays
auditable.

## Verification

Run these after every change; they define "done" for a change to this repository. All are
offline — none of them touch an Azure subscription. CI mirrors the Bicep-lint and
PSScriptAnalyzer checks (`.github/workflows/lint.yml`, D-39); PSScriptAnalyzer fails on
**Error** severity only.

```bash
# Bicep compiles and lints cleanly, and the params file compiles against it once a key is supplied
az bicep build --file infra/main.bicep --outfile /tmp/main.json
bicep lint infra/main.bicep
```

```powershell
# Every .ps1 parses under pwsh
Get-ChildItem scripts/*.ps1 | ForEach-Object {
  $e=$null; $t=$null
  [System.Management.Automation.Language.Parser]::ParseFile($_.FullName,[ref]$t,[ref]$e) | Out-Null
  if ($e.Count) { "FAIL $($_.Name)"; $e } else { "OK   $($_.Name)" }
}
```

```bash
# Every .sh passes bash -n (shellcheck if available), and cloud-init is valid YAML
for f in scripts/*.sh; do bash -n "$f" && echo "OK   $f"; done
python3 -c "import yaml; yaml.safe_load(open('infra/cloud-init.yml'))"
```

Then audit:

- **No secret values** anywhere in the tree, and no `sshPublicKey` default in
  `main.bicepparam`.
- **`infra/main.json` is committed and generated** — it is the compiled ARM template the
  portal button fetches via raw.githubusercontent.com (D-43). It must never be hand-edited
  and must stay in step with `infra/main.bicep`; regenerate with `az bicep build` (CI does
  this automatically on template changes).
- **docs ↔ file cross-references agree**: every script, workflow, and path named in the
  docs exists, and every artefact in the tree is named in the docs. (`publish-template.yml`
  must list `infra/cloud-init.yml` in its `paths:` — it is a template input.)
- **`backup.sh`'s upload prefix matches the lifecycle policy's `prefixMatch`** in
  `main.bicep`. They are set independently; if they drift, backups silently stop expiring.
- No paths outside this repository.

## Keeping this file current (the update plan)

This file is a living document. Update it **in the same change** that alters the thing it
describes, so a fresh agent can read only AGENTS.md + the docs and know the exact current
state, rules, and next step — without re-deriving anything.

| Trigger | What to update here |
|---|---|
| An artefact is added, removed, or changes shape | Update its entry under **Current state** |
| A new decision is recorded | Bump the D-range in "Read first" and "Pinned decisions" |
| A hard constraint changes | Edit "Hard constraints" |
| A verification step is added or changes | Edit "Verification" |
| A doc is corrected or a decision superseded | Ensure the summary here still matches the doc |

**Rule:** if AGENTS.md and reality disagree, AGENTS.md is wrong — fix it. The "Current
state" section is the single source of truth for *what exists*; keep it honest.