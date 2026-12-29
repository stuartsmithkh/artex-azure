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
source. *(Note: this folder currently lives untracked inside the parent `AgenticPenTesting`
workspace and is not yet initialised as its own git repo. It is designed to be standalone —
never commit through the parent repo.)*

## Current state

- **Design: complete and approved.** `README.md`, `LICENSE` (MIT), and
  `docs/ARCHITECTURE.md`, `docs/DECISIONS.md` (D-01…D-27), `docs/SECURITY.md`,
  `docs/RUNBOOK.md`, plus `IMPLEMENTATION.md` (the build spec).
- **Implementation: not started.** `infra/`, `scripts/`, and `.github/` do not exist yet.
- **Nothing is committed yet.** No `git commit` until explicit owner approval.
- **No Azure calls yet.** No subscription-mutating `az` calls; provisioning happens later,
  manually, under owner supervision, per `docs/RUNBOOK.md`.

## Read first

The docs are the contract. In order:

1. `README.md` — the public face and quick start.
2. `docs/ARCHITECTURE.md` — system design, Azure resources, VM data layout, deployment and
   backup model, idempotency rules.
3. `docs/DECISIONS.md` — decisions **D-01…D-27** with rationale. **Implement them; do not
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

`docs/DECISIONS.md` is the decision log (**D-01…D-27**); every non-obvious choice has its
rationale there. Record new choices as **new** entries (D-28, …). Never rewrite a past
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