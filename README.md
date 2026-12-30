# ARTEX on Azure

**Deploy [ARTEX](https://github.com/BaaRai/ARTEX) — a self-hosted autonomous penetration-testing platform — to your own Azure subscription.** One Bicep template, one VM, Docker Compose. Pick your region, VM, storage and AI model in the Azure Portal, or accept the recommended defaults. No Kubernetes, no Terraform, no Ansible, no Bastion.

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fstuartsmithkh%2Fartex-azure%2Fmain%2Finfra%2Fmain.json)

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Infra: Azure Bicep](https://img.shields.io/badge/infra-Azure%20Bicep-0078D4?logo=microsoftazure&logoColor=white)](infra/main.bicep)
[![ARTEX v0.7.2](https://img.shields.io/badge/ARTEX-v0.7.2-6f42c1)](https://github.com/BaaRai/ARTEX/releases)
[![lint](https://github.com/stuartsmithkh/artex-azure/actions/workflows/lint.yml/badge.svg)](https://github.com/stuartsmithkh/artex-azure/actions/workflows/lint.yml)
[![publish-template](https://github.com/stuartsmithkh/artex-azure/actions/workflows/publish-template.yml/badge.svg)](https://github.com/stuartsmithkh/artex-azure/actions/workflows/publish-template.yml)
[![Stars](https://img.shields.io/github/stars/stuartsmithkh/artex-azure?style=social)](https://github.com/stuartsmithkh/artex-azure/stargazers)

| Azure Portal — the *Deploy to Azure* template form | ARTEX — the running dashboard |
| :---: | :---: |
| ![Azure Portal Deploy to Azure template form](docs/assets/azure-portal.png) | ![ARTEX autonomous penetration-testing dashboard](docs/assets/artex-dashboard.png) |

Prefer a terminal? **[Five commands from your laptop](#quick-start)** — no portal, no browser.

> **Estimated Azure cost:** ≈ **$204/month** fixed (VM + disks + static IP, 24/7) plus Azure AI Foundry token usage (≈ $2–$120 for light-to-moderate use). A realistic light-use total is **≈ $210–$330/month**. Full breakdown and how to cut it: **[docs/COSTS.md](docs/COSTS.md)**.

---

## What this is

A production-shaped Azure deployment for ARTEX, an autonomous penetration-testing platform. It provisions the **whole stack as infrastructure**: the VM, Key Vault, backup storage, a locked-down NSG, and an **Azure AI Foundry** account for the LLM backend.

The app runs under **Docker Compose**, pulls its secrets from Key Vault through a **managed identity** (no credentials in the repo or in the deploy command line; at bootstrap they land in a 0600 file owned by the `artex` service account), and is reachable **only through an SSH tunnel** — the console binds to loopback and the NSG has no rule for any application port, so there is no public app port and no reverse proxy.

**What this is not:** not a Kubernetes chart, not a Terraform module, not a SaaS, and not a tool for attacking systems you do not own. "Production-shaped" means it is built for real, long-running use — hardening, backups, least-privilege IAM — not that it is a managed or multi-tenant service; you operate and secure a single VM.

## Design principles

- **Your subscription, your control.** Your VM, your data. The LLM backend uses the **EU Data Zone** (`DataZoneStandard`), which Microsoft describes as processing inference within applicable EU data-boundary commitments — not a guarantee that inference stays in one region. Azure states prompts and completions are not used to train the underlying Foundry models.
- **No public application ingress.** The NSG denies inbound traffic from the internet except the Azure platform fabric and a temporary rule for your current IP, and the app binds to loopback only.
- **Least privilege, actually enforced.** The VM's identity gets a custom *Storage Backup Writer* role with **no delete permission**, scoped to the backup container — and *Key Vault Secrets User* scoped **per secret**, not per vault.
- **No secrets in the repo, ever.** Application secrets are generated once into Key Vault and never regenerated. Your SSH key is a required Bicep parameter with **no default** and is never committed.
- **Local-first, no CI deployment.** Provision, update, back up, and restore entirely from your laptop with `az` and `pwsh`. There is deliberately **no deployment workflow** — the CLI and the portal button run the same template, so CI would be a third path to the same place, at the cost of a standing Azure credential (D-33).
- **Auditable.** Every non-obvious choice is recorded with rationale in [docs/DECISIONS.md](docs/DECISIONS.md) — 43 decisions, D-01 … D-43.

## At a glance

| | |
|---|---|
| **What it deploys** | [ARTEX](https://github.com/BaaRai/ARTEX) autonomous penetration-testing platform |
| **Shape** | Single Azure VM + Docker Compose (no orchestration layer) |
| **Infrastructure as code** | Azure Bicep — 17 resources, one template |
| **Region** | `swedencentral` (Sweden Central) by default |
| **VM** | `Standard_D4s_v5` — 4 vCPU / 16 GB, 128 GB OS + 256 GB data disk |
| **OS** | Ubuntu 24.04 LTS (Noble), gen2 |
| **LLM backend** | Azure AI Foundry — GPT-6 Luna, EU data zone (`DataZoneStandard`), 550k TPM |
| **Secrets** | Azure Key Vault, read via system-assigned managed identity |
| **Backups** | Nightly `pg_dump` + `keys/` + `data/` to blob, 14-day lifecycle |
| **Estimated cost** | ≈ $204/month fixed + LLM usage — see [COSTS.md](docs/COSTS.md) |
| **Network** | Loopback-only app (`127.0.0.1:8787`), SSH tunnel access, NSG closed by default |
| **Operator tooling** | PowerShell 7+ (`pwsh`) — Windows, Linux, macOS |
| **VM tooling** | bash |
| **License** | MIT |

## Architecture

```
your laptop ──SSH tunnel──► VM ──Docker Compose──► artex + runner + postgres
                             │  (loopback :8787 only — no public app port)
                             ├── managed identity ──► Key Vault     (secrets)
                             ├── managed identity ──► Blob storage  (nightly backups)
                             └── OpenAI-compatible ─► Azure AI Foundry (LLM)
```

Full design, the complete resource list, VM data layout, and the deployment and backup model are in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Features

- **One-command provisioning** — `what-if` by default, `apply` only when you say so.
- **Azure AI Foundry LLM backend** — model, version, SKU, and rate limit are all parameters; consumed by ARTEX through its OpenAI-compatible endpoint.
- **Managed-identity secret access** — six secrets fetched from Key Vault at bootstrap into a 0600 file owned by the service account; never passed as a CLI argument, never committed.
- **SSH-tunnel-only access** — no public application endpoint, no inbound app port, no reverse proxy.
- **Nightly backups** — `pg_dump` plus `keys/` and `data/` tars to blob storage via managed identity, with automatic 14-day expiry. Backups are encrypted **at rest** by Azure Storage (not end-to-end encrypted); see the accepted-risk register in `docs/SECURITY.md`.
- **Hardened host** — IMDS/host-agent isolation for Docker bridge traffic, `ufw` mirroring the NSG, key-only SSH for a single user, `fail2ban`, automatic security updates, loopback-only app bind.
- **Repeatable by design** — re-running a step is safe and existing secrets are never regenerated; operational exceptions are documented in the runbook.

## Quick start

```powershell
# 1. Provision the infrastructure
#    Prompts for the SSH public key, or reads $env:ARTEX_SSH_PUBKEY — never committed.
pwsh scripts/deploy-azure.ps1 -Action apply

# 2. Generate + store app secrets, and fetch the Foundry key/endpoint/model
#    Copy the printed output to your password manager.
pwsh scripts/setup-secrets.ps1

# 3. Open SSH for your current IP
pwsh scripts/allow-ip.ps1

# 4. Bootstrap the app on the VM
#    The whole scripts/ tree is streamed over SSH stdin — no /tmp copies.
#    -Suffix must match the resourceSuffix you provisioned with; -Tag pins the ARTEX release.
tar -C scripts -czf - . | ssh artex@<vm-ip> "sudo mkdir -p /srv/artex/src && sudo tar -xzf - -C /srv/artex/src && sudo bash /srv/artex/src/bootstrap.sh -Suffix <suffix> -Tag v0.7.2"

# 5. Tunnel in and browse http://localhost:8787
ssh -L 8787:127.0.0.1:8787 artex@<vm-ip>
```

Operating procedures — update, backup, restore, grow the disk, tear down — are in [docs/RUNBOOK.md](docs/RUNBOOK.md).

## Deploy to Azure (portal button)

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fstuartsmithkh%2Fartex-azure%2Fmain%2Finfra%2Fmain.json)

The button opens the Azure Portal with this stack pre-loaded, compiled from `infra/main.bicep`. Bicep stays the single source of truth; the compiled ARM template is committed at `infra/main.json` and regenerated by CI, and the button fetches it from `raw.githubusercontent.com`, which serves the CORS headers (`Access-Control-Allow-Origin: *`) the portal's browser-side fetch requires. A GitHub *release-asset* download does not: it 302-redirects to a signed blob URL with no CORS header, which the browser blocks (D-43). A copy is also published as the rolling `template` release asset for provenance (D-30).

Everything is a parameter, so you can tune the deployment instead of accepting a fixed shape. Two fields are **required**; the rest are pre-filled with the documented defaults and can be changed.

**Required:**

| Field | What to enter |
|---|---|
| `resourceSuffix` | 1–15 lowercase letters/digits, **globally unique** — it is part of the storage, Key Vault, and Foundry names. Pick your own and keep it stable; you pass the same value to `bootstrap.sh -Suffix` (D-28). |
| `sshPublicKey` | Your SSH **public** key for the VM's `artex` user. Stored nowhere but Azure; the deploy fails without it. |

**Configurable (pre-filled with defaults):**

| Setting | Parameter | Default |
|---|---|---|
| Region | `location` | `swedencentral` |
| VM size | `vmSize` | `Standard_D4s_v5` (4 vCPU / 16 GB) |
| OS disk | `osDiskSizeGb` | 128 GiB |
| Data disk | `dataDiskSizeGb` | 256 GiB |
| LLM model | `foundryModelName` | `gpt-6-luna` |
| LLM SKU / capacity | `foundrySku` / `foundryCapacity` | `DataZoneStandard` / 550 |

The OS image (Ubuntu 24.04 LTS gen2) and the admin username (`artex`) are intentionally **not** free choices: the bootstrap scripts assume Ubuntu 24.04 and that service account, so changing them would break bring-up. Cost scales with `vmSize`, the two disk sizes, and Foundry capacity — see [docs/COSTS.md](docs/COSTS.md).

**Before you click:**

- Rights to create resource groups, VMs, Key Vault, storage, and an AI Foundry account — **plus role-assignment rights**. The template assigns a custom *Storage Backup Writer* role, and **Contributor alone is not enough**.
- Quota for `Standard_D4s_v5` and Foundry `DataZoneStandard` capacity 550 in your chosen region.
- **If you change `location`, check the model first.** Model availability is region-dependent
  (D-27), and the default `foundryModelName` (`gpt-6-luna`) is not offered everywhere. A model
  that does not exist in your region fails the deployment **at the Foundry step — after the VM
  and Key Vault are already created and billing.** Verify before you deploy:

  ```azurecli
  az cognitiveservices model list --location <your-region> --output table
  ```

  If the model is absent, either keep `swedencentral` or change `foundryModelName` to one that
  your region offers. Everything else — VM size, disk sizes, image reference — is region-safe.

**What the button does NOT do:** it provisions infrastructure only. App secrets are still generated with `scripts/setup-secrets.ps1`, SSH access opened with `scripts/allow-ip.ps1`, and the application bootstrapped per [Quick start](#quick-start) steps 2–5. The portal path and the CLI path produce **identical** infrastructure.

> The button resolves the template from a **public** repository. If the repo is private, or `infra/main.json` is stale/missing, the portal fetch fails — use the CLI path above, or regenerate with `pwsh scripts/publish-template.ps1` (D-43).

## Security

Built around a fail-closed posture:

- **No secrets in the repo.** Application secrets live in Key Vault, fetched by the VM's managed identity. The SSH public key is a required Bicep parameter with **no default**. There are no GitHub repo secrets at all — the one workflow has no Azure access. Only non-sensitive config is committed.
- **Least privilege.** Custom *Storage Backup Writer* role — **no delete** — scoped to the backup container. *Key Vault Secrets User* scoped **per secret**.
- **Network closed by default.** NSG admits nothing inbound except the Azure fabric and a temporary SSH rule for your IP; ARTEX is loopback-only.
- **Repository hygiene.** `.gitignore` blocks `.env` files and temporary deploy artefacts from ever being staged.

Full hardening detail, container and IMDS isolation, secret-handling invariants, and the accepted-risk register are in [docs/SECURITY.md](docs/SECURITY.md).

## FAQ

**Do I need Kubernetes?** No. One VM, one Compose project. That is the point — there is nothing else to operate.

**Can I run this outside Azure?** No. The design is Azure-specific: Key Vault, managed identity, blob storage, and Azure AI Foundry.

**Which regions work?** `swedencentral` is the documented default and the one the model defaults are verified against. Model availability is region-dependent (D-27) — check before changing it.

**Is my data used to train models?** Microsoft states prompts and completions are not used to train the underlying Azure AI Foundry models, and the LLM backend uses the **EU Data Zone** (`DataZoneStandard`). That restricts inference processing to applicable EU data-boundary commitments — it is not a guarantee that inference runs in a single region. See Microsoft's Azure AI Foundry data, privacy, and residency documentation for the current commitments.

**What happens to my secrets?** They are generated once into Key Vault and never regenerated. The VM reads them at bootstrap via managed identity into a 0600 file owned by the service account — no secret is passed as a CLI argument or committed to the repo.

**Can I tear it all down?** Yes — `docs/RUNBOOK.md` covers destroy. Key Vault has purge protection and a 90-day soft-delete window.

**Is this for attacking systems I don't own?** No. ARTEX is a penetration-testing platform; use it only against systems you own or are authorised to test.

## Documentation

| Doc | Contents |
|---|---|
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | System design: Azure resources, repo layout, data layout, deployment model |
| [docs/DECISIONS.md](docs/DECISIONS.md) | Decision log with rationale (D-01 … D-43) |
| [docs/SECURITY.md](docs/SECURITY.md) | Hardening, container isolation, secret handling, accepted risks |
| [docs/RUNBOOK.md](docs/RUNBOOK.md) | All operating procedures: provision, access, update, backup, restore, grow, destroy |
| [docs/COSTS.md](docs/COSTS.md) | Estimated Azure cost of the default configuration, and how to control it |
| [CONTRIBUTING.md](CONTRIBUTING.md) | How to contribute: read order, hard rules, verification suite |
| [SECURITY.md](SECURITY.md) | Vulnerability-disclosure policy (the deployed system's hardening is in `docs/SECURITY.md`) |

## Contributing

This is a **design-first** repository: the docs are the contract, and every non-obvious choice is recorded with rationale in [docs/DECISIONS.md](docs/DECISIONS.md). Before opening a pull request, read the architecture and the decision log — if implementation reality and the docs disagree, **flag it** rather than silently changing the design. [CONTRIBUTING.md](CONTRIBUTING.md) covers the mechanics; security reports go through [SECURITY.md](SECURITY.md), not public issues.

## License

Released under the **MIT License** — see [LICENSE](LICENSE).

```text
SPDX-License-Identifier: MIT
```

## Acknowledgements

- [ARTEX](https://github.com/BaaRai/ARTEX) by [BaaRai](https://github.com/BaaRai) — the autonomous penetration-testing platform this repository deploys.