# AGENTS.md — ARTEX on Azure

Guidance for AI coding agents (and humans) working in this repository. **Read this first,
then the docs it points to.** This file is a living quick-reference — see
[Keeping this file current](#keeping-this-file-current-the-update-plan) for the plan to
update it as implementation proceeds.

## What this is

**artex-azure** is a standalone repository containing the complete design — and, once
implemented, the artefacts — for deploying [ARTEX](https://github.com/BaaRai/ARTEX), a
self-hosted autonomous penetration-testing platform, to a **single Azure VM**. It provisions
the VM, Key Vault, backup storage, a locked-down NSG, and an **Azure AI Foundry** LLM account
with **Bicep**, runs the app under **Docker Compose**, and is reachable only through an SSH
tunnel. No Kubernetes, no Terraform, no Ansible, no Bastion.

It depends on nothing outside itself: no parent repo, no sibling checkouts, no vendored ARTEX
source. *(This is now its own initialised git repo with a private remote — see "Current state".
It is designed to be standalone — never commit through any parent workspace.)*

## Current state

- **Design: complete and approved.** `README.md`, `LICENSE` (MIT), and
  `docs/ARCHITECTURE.md`, `docs/DECISIONS.md` (D-01…D-30), `docs/SECURITY.md`,
  `docs/RUNBOOK.md`, plus `IMPLEMENTATION.md` (the build spec).
- **Repo: initialised and pushed.** Own git repo, branch `main`, remote `origin` =
  `github.com/stuartsmithkh/artex-azure` (private). Commits are made under explicit owner
  approval and pushed (the owner approved this for the implementation work).
- **Implementation: in progress — build-order steps 1–7 COMPLETE (infra + PowerShell operator
  scripts + VM-side bash scripts). Step 8 (RUNBOOK re-verification) done alongside. Step 9
  (GitHub Actions layer) explicitly deferred per owner direction — not needed for the first
  manual deploy (D-10).**
  - `infra/main.bicep` — full resource stack: VM (Standard_D4s_v5, Ubuntu 24.04 gen2, system MI,
    WALA SSH, data disk), NSG (closed + fabric exception, D-21), VNet/subnet, Key Vault (RBAC,
    purge protection) with the six app secrets + per-secret *Key Vault Secrets User* assignments,
    Storage + `artex-backups` container + 14-day lifecycle, custom **Storage Backup Writer** role
    (no delete, D-08/D-11), and the Azure AI Foundry account/project/deployment (D-20, D-27). The
    three globally-scoped names (storage/Key Vault/Foundry) derive from `resourceSuffix`, not a
    hash (D-28). `az bicep build` is clean (0 errors, 0 warnings).
  - `infra/main.bicepparam` — non-secret defaults only (including `resourceSuffix = 'env'`, D-28);
    `sshPublicKey` deliberately omitted (D-06). Compiles against `main.bicep` once the key is
    supplied at deploy time.
  - `infra/cloud-init.yml` — VM first-boot hardening implementing every item in
    `docs/SECURITY.md` → "VM hardening" (IMDS/host-agent isolation as a script + the
    `artex-imds-isolation` systemd unit, ordered ufw allowances, SSH hardening, `daemon.json`,
    sysctl, data-disk format/mount by UUID). Valid YAML; embedded bash passes `bash -n`.
  - `scripts/deploy-azure.ps1` — operator-side infra wrapper (build-order step 2). `-Action
    what-if|apply` (default `what-if`), optional `-Subscription`/`-ResourceGroup`; reads the
    non-secret defaults from `infra/main.bicepparam` and validates `resourceSuffix`
    case-sensitively (D-28); takes the SSH key from `$env:ARTEX_SSH_PUBKEY`
    or a prompt and folds it into a **temp** `.bicepparam` (deleted in a `finally` block, gitignored
    via `.deploy-*`) passed once via `--parameters` (the az restriction that forbids combining a
    bicepparam with extra `--parameters` args); creates the RG idempotently. AST-parses clean; the
    temp-file mechanism was proven offline with `az bicep build-params` (exit 0).
  - `scripts/setup-secrets.ps1` — one-time secret bootstrap (build-order step 3). Discovers the
    KV + Foundry account by resource type in the RG (no `output`s in `main.bicep`; listing by type
    avoids depending on the D-28 `resourceSuffix`), then
    generates the three app secrets **only where absent** with `RandomNumberGenerator` (≥256-bit,
    base64url) — never `Get-Random`, never regenerated — and fetches the Foundry key/endpoint/model
    (D-20). Secret values go to a **0600 temp file** (icacls/chmod, deleted in `finally`) and are
    pushed via `az keyvault secret set --file`, never as CLI args (D-19b). New values printed once.
    AST-parses clean; RNG/file-write/icacls primitives verified offline.
  - `scripts/allow-ip.ps1` — temporary SSH access (build-order step 4, D-04/D-19d). Resolves the
    caller's public IPv4 (echo services + validation), creates/refreshes an inbound `tmp-ssh-<ip>`
    NSG rule for TCP/22 from `<ip>/32` (source always /32), `-Remove` deletes it, and every normal
    run **sweeps stale `tmp-ssh-*` rules** (source ≠ current IP) so an IP change self-heals. Prints
    the full open-rule list at the end of every run. NSG rules support **no tags**, so the
    creation-time "tag" lives in `--description`. AST-parses clean; IP resolution, rule
    normalisation (nested + flat ARM JSON), and sweep matching verified offline.
  - `scripts/pins.txt` — the four `ghcr.io/baarai/*` **v0.7.2** image digests (verified against
    GHCR via `docker buildx imagetools inspect`), the only source of digests on the VM (D-26a).
    postgres is digest-pinned upstream; no entry needed.
  - `scripts/deploy.sh` — VM-side idempotent update (build-order step 6): refuses to run before
    bootstrap, verifies the DOCKER-USER IMDS drops (D-17), fetches/checks out the tag or commit
    SHA (D-22), **refuses any tag without a pins.txt entry**, pulls by digest + re-tags locally,
    updates `ARTEX_IMAGE_TAG` in `.env`, `up -d` via the validated invocation (D-29),
    loopback health-checks. Runs from its installed `/srv/artex` copy (D-26c).
  - `scripts/bootstrap.sh` — VM first-run setup (build-order step 5): validates `-Suffix`/`-Tag`,
    creates the `/srv/artex` layout, clones/refreshes ARTEX, reads the six KV secrets via the VM
    MI into `.env` (0600) + the four Foundry vars (D-20), writes `artex.conf` + the pgdata-path
    override, installs `deploy.sh`/`backup.sh`/`pins.txt` (refresh each run, D-26c), installs the
    nightly 03:30 backup cron, starts the stack, health-checks.
  - `scripts/backup.sh` — nightly backup (build-order step 7): `pg_dump -Fc` via
    `compose exec` (no password in argv, D-19b) + tars of `data/` (excl. live `pgdata`) and
    `keys/` → three blobs under a timestamp prefix via `--auth-mode login` → verify size →
    delete staging. Failure writes `backups/backup.failed` + keeps staging; **no blob deletion**
    (D-16). Runs as `artex` (cron) or root; sudo for docker/tar.
  - `.gitattributes` — `*.sh`/`pins.txt` forced to LF so a CRLF checkout can never be streamed
    to the Linux VM.
  - `.github/workflows/publish-template.yml` + `scripts/publish-template.ps1` — the "Deploy to
    Azure" button layer (D-30): compiles `infra/main.bicep` → `main.json` (offline `az bicep
    build`, no Azure login/secrets) and publishes it as the asset of a rolling GitHub release
    tagged `template`, consumed by the README portal button. Workflow runs on push to `main`
    touching `infra/main.bicep` + manual dispatch; the `.ps1` is the human path. **Distinct from
    the deferred step-9 deploy layer** (no OIDC, no `production` environment, no subscription
    access). Button is live only once the repo is public.
  - **Not started:** the step-9 deploy workflows (`infra.yml`/`deploy.yml`) and
    `setup-github.ps1` (deferred by owner, D-10).
- **No subscription-mutating Azure calls yet.** All validation is offline (`az bicep build` /
  `build-params`, pwsh AST parse, `bash -n`); provisioning happens later, manually, under owner
  supervision, per `docs/RUNBOOK.md`.

## Read first

The docs are the contract. In order:

1. `README.md` — the public face and quick start.
2. `docs/ARCHITECTURE.md` — system design, Azure resources, VM data layout, deployment and
   backup model, idempotency rules.
3. `docs/DECISIONS.md` — decisions **D-01…D-30** with rationale. **Implement them; do not
   re-litigate or redesign them.**
4. `docs/SECURITY.md` — hardening, container/IMDS isolation, secret-handling invariants,
   accepted-risk register.
5. `docs/RUNBOOK.md` — the operating procedures the scripts must support.
6. `IMPLEMENTATION.md` — the build order, hard constraints, and verification checklist.

If implementation reality and the docs disagree, **stop and flag it** — never silently change
the design. Where the docs reference upstream ARTEX details (compose structure, env var names,
image refs), verify against the real upstream repo and reconcile in the docs only with an
explicit flag for review.

## Hard constraints

- **No `git commit`** until explicit approval is given.
- **No Azure-mutating calls** — nothing that touches a subscription (`az group/vm/keyvault/
  storage/...`). Validation is **offline only**: `az bicep build`, pwsh AST parse, `bash -n`.
- **No secrets in the repo.** `sshPublicKey` is a required Bicep parameter with **no default**
  — never in `main.bicepparam`, never committed. The CI identifiers (`AZURE_CLIENT_ID`,
  `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, `ARTEX_SSH_PUBKEY`) are GitHub repo *secrets*,
  never files. Only non-sensitive config (region, sizes) is committed.
- Operator-side scripts are **PowerShell** (must run under `pwsh` on Windows/Linux/macOS);
  VM-side scripts are **bash**.
- No Kubernetes, Terraform, Ansible, Bastion, or any Azure service beyond those listed in
  `docs/ARCHITECTURE.md` → "Azure resources".
- **Idempotency is a requirement**, not a nice-to-have. Secrets are never regenerated once
  created.

## Build order

`IMPLEMENTATION.md` → "Build order" is the authoritative, step-by-step plan (infra →
PowerShell scripts → bash scripts → `pins.txt` → runbook re-verification → optional GitHub
layer). Implement it in that order; do not reorder or re-derive it without flagging.

## Pinned decisions

`docs/DECISIONS.md` is the decision log (**D-01…D-30**); every non-obvious choice has its
rationale there. Record new choices as **new** entries (D-31, …). Never rewrite a past
entry's rationale — a correction gets a new entry that supersedes it, so the trail stays
auditable.

## Verification (local only — no Azure calls)

`IMPLEMENTATION.md` → "Verification" lists the checks that define "done" for each file:
`az bicep build` succeeds and `main.bicepparam` compiles against it; every `.ps1` parses
under pwsh; every `.sh` passes `bash -n` (and shellcheck if available); `cloud-init.yml` is
valid YAML; docs↔file cross-references are consistent; and a grep audit confirms no secret
values, no `sshPublicKey` default, and no paths outside this repository. Run these after
every change.

## Keeping this file current (the update plan)

This file is a living document. Update it **in the same change** that alters the thing it
describes, so a fresh agent can read only AGENTS.md + the docs and know the exact current
state, rules, and next step — without re-deriving anything.

| Trigger | What to update here |
|---|---|
| A build-order step is completed | Move it out of "Implementation: not started" into **Current state**, naming the artefact path |
| A new decision is recorded | Bump the D-range in "Read first" and "Pinned decisions" |
| A hard constraint changes | Edit "Hard constraints" |
| Repo layout changes (new dir/file) | Update "Current state" and any affected pointer |
| A doc is corrected or a decision superseded | Ensure the summary here still matches the doc |

**Rule:** if AGENTS.md and reality disagree, AGENTS.md is wrong — fix it, or flag it if the
change needs owner input. The "Current state" section is the single source of truth for
*where the work is*; keep it honest on every step.