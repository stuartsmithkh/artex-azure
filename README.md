# ARTEX on Azure

> One-command Azure deployment for [ARTEX](https://github.com/BaaRai/ARTEX) — a self-hosted
> autonomous penetration-testing platform.

Provisions everything ARTEX needs to a **single Azure VM** with **Bicep**: the VM, Key Vault,
backup storage, a locked-down NSG, and an **Azure AI Foundry** account for the LLM backend.
The app runs under **Docker Compose**, pulls its secrets from Key Vault via a **managed
identity**, and is reachable **only through an SSH tunnel**. No Kubernetes, no Terraform, no
Ansible, no Bastion — and every operation has a local `az` CLI path.

## Why

- **Single VM, minimal footprint.** One Bicep template, one VM, one Compose project. Nothing
  to operate beyond the box itself.
- **Sovereign by design.** Your data, your subscription, your VM. The LLM backend can be
  pinned to an EU data zone so inference stays in-region. Azure does not train on your data.
- **No secrets in the repo — ever.** Application secrets live in Azure Key Vault and are read
  by the VM's managed identity at bootstrap. The operator's SSH key and the CI Azure
  identifiers are never committed (see [Security](#security)).
- **Local-first.** GitHub Actions is optional and manual-only. You can provision, update,
  back up, and restore entirely from your laptop with `az` and `pwsh`.

## Features

- **One-command provisioning** — `what-if` by default, `apply` when you say so.
- **Azure AI Foundry LLM backend** — default **GPT-6 Luna** in the **EU data zone**
  (`DataZoneStandard`), consumed by ARTEX through its OpenAI-compatible endpoint. The model,
  version, SKU, and rate limit are all parameters.
- **Managed-identity secret access** — the VM reads six secrets from Key Vault; no secret is
  ever written to disk in the clear or passed as a CLI argument.
- **SSH-tunnel-only access** — ARTEX binds to loopback (`127.0.0.1:8787`). No inbound app
  port, no public IP exposure, no reverse proxy.
- **Nightly encrypted backups** — `pg_dump` + `keys/` + `data/` tars to blob storage via
  managed identity, with a 14-day lifecycle policy.
- **Hardened host** — IMDS/host-agent isolation for Docker bridge traffic, `ufw` mirroring the
  NSG, key-only SSH for a single user, `fail2ban`, automatic security updates, and a
  loopback-only app bind.

## Architecture

```
your laptop ──SSH tunnel──► VM ──Docker Compose──► artex + runner + postgres
                             │  (loopback :8787 only)
                             ├── managed identity ──► Key Vault   (secrets)
                             ├── managed identity ──► Blob storage (backups)
                             └── OpenAI-compatible ─► Azure AI Foundry (LLM)
```

The NSG admits **no inbound traffic** except the Azure platform fabric (for the VM agent /
run-command) and a temporary rule for your current IP. Full design, resource list, VM data
layout, and the deployment/backup model are in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Prerequisites

- An **Azure subscription** with rights to create resource groups, VMs, Key Vault, storage,
  and a Cognitive Services / AI Foundry account.
- **Azure CLI** 2.60+ (the `az cognitiveservices` commands need it).
- **PowerShell 7+** (`pwsh`) — Windows, Linux, or macOS.
- **bash**, **ssh**, and **tar** on the machine you bootstrap from.
- **Docker** with `buildx` — for resolving image digests during verification.

## Quick start

```powershell
# 1. Provision infrastructure
#    (prompts for the SSH public key, or reads $env:ARTEX_SSH_PUBKEY — never committed)
pwsh scripts/deploy-azure.ps1 -Action apply

# 2. Generate + store app secrets and fetch the Foundry key/endpoint/model
#    (copy the printed output to your password manager)
pwsh scripts/setup-secrets.ps1

# 3. Open SSH for your current IP
pwsh scripts/allow-ip.ps1

# 4. Bootstrap the app (whole scripts/ tree streamed over SSH stdin — no /tmp copies).
#    -Suffix must be the same resourceSuffix you provisioned with; -Tag pins the ARTEX release.
tar -C scripts -czf - . | ssh artex@<vm-ip> "sudo mkdir -p /srv/artex/src && sudo tar -xzf - -C /srv/artex/src && sudo bash /srv/artex/src/bootstrap.sh -Suffix <suffix> -Tag v0.7.2"

# 5. Tunnel in and browse http://localhost:8787
ssh -L 8787:127.0.0.1:8787 artex@<vm-ip>
```

Operating procedures — update, backup, restore, grow the disk, tear down — are in
[docs/RUNBOOK.md](docs/RUNBOOK.md).

## Deploy to Azure (portal button)

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fgithub.com%2Fstuartsmithkh%2Fartex-azure%2Freleases%2Fdownload%2Ftemplate%2Fmain.json)

Prefer a browser to a terminal? The button opens the Azure Portal with this
repository's infrastructure stack pre-loaded, compiled from
`infra/main.bicep` (the compiled ARM template is published as a generated
release asset — D-30; Bicep remains the single source of truth).

The form asks for **two things**:

| Field | What to enter |
|---|---|
| `resourceSuffix` | 1–15 lowercase letters/digits, **globally unique** (it is part of the storage, Key Vault, and Foundry names). Pick your own and keep it stable — you pass the same value to `bootstrap.sh -Suffix` (D-28). |
| `sshPublicKey` | Your SSH **public** key for the VM's `artex` user. Never stored anywhere but Azure; the deploy fails without it. |

Everything else (region `swedencentral`, VM size, disk sizes, Foundry model
and SKU) is pre-filled with the documented defaults.

**Before you click:**

- Rights to create resource groups, VMs, Key Vault, storage, and an AI Foundry
  account — **plus** role-assignment rights (the template defines a custom
  *Storage Backup Writer* role and assigns it; Contributor alone is not enough).
- Quota for `Standard_D4s_v5` and Foundry `DataZoneStandard` capacity 50 in
  your chosen region; model availability is region-dependent (D-27) — keep
  `swedencentral` unless you have verified the model exists elsewhere.

**What the button does NOT do:** it provisions infrastructure only. App
secrets are still generated and stored with `scripts/setup-secrets.ps1`, SSH
access opened with `scripts/allow-ip.ps1`, and the application bootstrapped on
the VM per [Quick start](#quick-start) steps 2–5 / [docs/RUNBOOK.md](docs/RUNBOOK.md)
§1.2–1.4. The portal path and the CLI path produce identical infrastructure;
nothing else changes.

> The button resolves the template from a **public** repository. If this repository is
> ever private (or the release asset is missing), the portal fetch fails — use the CLI
> Quick start above, or regenerate the asset with
> `pwsh scripts/publish-template.ps1` (D-30).

## Security

This deployment is built around a fail-closed posture:

- **No secrets in the repo.** Application secrets live in Key Vault, fetched by the VM's
  managed identity. The SSH public key is a required Bicep parameter with **no default**; the
  CI identifiers (`AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`) live in
  GitHub repo **secrets**. Only non-sensitive config (region, sizes) is committed.
- **Least privilege.** The VM's identity gets a custom *Storage Backup Writer* role (no
  delete) scoped to the backup container, and *Key Vault Secrets User* scoped **per secret**.
- **Network closed by default.** The NSG admits nothing inbound except the Azure fabric and a
  temporary SSH rule for your IP; ARTEX itself is loopback-only.
- **Repository hygiene.** `.gitignore` blocks `.env` files and temporary deploy artefacts from
  ever being staged.

Full hardening detail, container/IMDS isolation, secret-handling invariants, and the
accepted-risk register are in [docs/SECURITY.md](docs/SECURITY.md).

## Documentation

| Doc | Contents |
|---|---|
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | System design: Azure resources, repo layout, data layout, deployment model |
| [docs/DECISIONS.md](docs/DECISIONS.md) | Decision log with rationale (D-01 … D-31) |
| [docs/SECURITY.md](docs/SECURITY.md) | Hardening, container isolation, secret handling, accepted risks |
| [docs/RUNBOOK.md](docs/RUNBOOK.md) | All operating procedures: provision, access, update, backup, restore, grow, destroy |

## Contributing

This is a **design-first** repository: the docs are the contract, and every non-obvious choice
is recorded with rationale in [docs/DECISIONS.md](docs/DECISIONS.md). Before opening a pull
request, read the architecture and decision log — if implementation reality and the docs
disagree, flag it rather than silently changing the design.

## License

Released under the **MIT License** — see [LICENSE](LICENSE).

```text
SPDX-License-Identifier: MIT
```

## Acknowledgements

- [ARTEX](https://github.com/BaaRai/ARTEX) by [BaaRai](https://github.com/BaaRai) — the
  autonomous penetration-testing platform this repository deploys.
