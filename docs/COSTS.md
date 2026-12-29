# Estimated Azure Costs

Approximate monthly cost of the **default configuration** in `infra/main.bicep` — `swedencentral`,
`Standard_D4s_v5`, 128 GiB OS disk, 256 GiB data disk, Foundry `DataZoneStandard` capacity 50.

> **These are estimates, not quotes.** Prices are US-dollar list prices for **Sweden Central**,
> queried from the public Azure Retail Prices API on **2026-12-29**. They exclude taxes, support
> plans, and any negotiated agreement rate, and they change without notice. Verify against the
> [Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/) before budgeting,
> and expect your first invoice to differ from this document.

## Summary

| | Monthly | Notes |
|---|---|---|
| **Fixed** (VM + disks + IP, running 24/7) | **≈ $204** | Billed while the VM is *running*; see cost control below |
| **Foundry tokens** (variable) | **$2 – $120+** | Depends entirely on usage; can exceed the fixed cost |
| **Storage + Key Vault** | **< $5** | A few GB of backups; Key Vault operations are negligible |
| **Realistic total, light use** | **≈ $210 – $330** | |
| **Worst case, sustained heavy agent use** | **≈ $1,500** | 50k TPM saturated around the clock — see the ceiling below |

The single most important thing to understand: **the Foundry account has no fixed cost.** It is
metered per token. The VM is what bills you while you sleep.

## Fixed costs

| Resource | Detail | Monthly | Basis |
|---|---|---|---|
| `Standard_D4s_v5` VM | 4 vCPU / 16 GiB, Linux, 24/7 | **$148.92** | $0.204/hr × 730 hrs |
| Data disk | 256 GiB `Premium_LRS` (**P15** tier) | **$41.81** | Per-disk month |
| OS disk | 128 GiB `StandardSSD_LRS` (**E10** tier) | **$9.60** | Per-disk month |
| Public IP | Standard, **static** | **$3.65** | $0.005/hr × 730 hrs |
| | **Total** | **≈ $203.98** | |

The OS disk is deliberately **Standard SSD, not Premium** (`storageProfile.osDisk.managedDisk.storageAccountType:
StandardSSD_LRS` in `infra/main.bicep`) — the OS does not need Premium IOPS, and Premium would
cost roughly 4× more for no benefit here. The **data** disk is Premium because the Postgres data
directory lives on it (D-09).

Disk tiers are sized to real tier boundaries: 128 GiB = P10/E10 and 256 GiB = **P15**. Neither
falls between tiers, so you pay for exactly the capacity you provision.

> **Note on the data disk:** at 256 GiB you are billed **$41.81/month whether you use 10 GiB or
> 256 GiB.** Azure Premium SSD is provisioned-size billing, not used-size. Growing the disk online
> (D-09) raises the bill immediately.

## Variable costs — Azure AI Foundry

`DataZoneStandard` with `foundryCapacity: 50` is a **rate limit, not a reservation**. It caps
throughput at ~50k tokens per minute (D-27); it does **not** bill you for idle capacity. You pay
per million tokens, and the price depends on context length and direction:

| `gpt-6-luna`, Data Zone standard | Per 1M tokens |
|---|---|
| Short-context input | $0.12 |
| Short-context output | $0.60 |
| Long-context input | $0.22 – $0.24 |
| Long-context output | $0.825 – $0.90 |
| Cached input / cache write (short) | $0.1375 – $0.15 |

Output tokens cost **5× input**, so an agent that generates long reports costs materially more
than one that reads long prompts. Prompt caching (the `Cd Wr` meters) reduces input cost
substantially when the same context is re-sent — which an autonomous agent does constantly.

Illustrative months:

| Usage pattern | Tokens | ≈ Cost |
|---|---|---|
| Light — poking at it | 10M in / 2M out | **$2.40** |
| Moderate — regular task runs | 100M in / 20M out | **$24.00** |
| Heavy — sustained agent work | 500M in / 100M out | **$120.00** |
| **Hard ceiling** | 50k TPM saturated 24/7 (~2,190M tokens) | **$263 – $1,314** |

The ceiling is worth internalising: **the TPM limit is not a spend ceiling.** A runaway agent
looping against the model can hit it continuously. The realistic worst case is a few hundred
dollars a month, but it is bounded by usage, not by configuration. See D-27(d) — capacity is a
*rate* bound, and the mitigations against runaway spend are ARTEX's own task budgets plus the
NSG closure, not the Azure quota.

## Negligible in practice

| Resource | Detail | Monthly |
|---|---|---|
| Storage account | `Standard_LRS`, Hot tier, ~10 GB of backups @ $0.0184/GB | **< $0.20** |
| Blob transactions | $0.05 per 10k writes — a nightly backup is a handful | **< $0.01** |
| Key Vault | $0.03 per 10k operations; a few reads at boot | **< $0.01** |
| Data egress | ~$0.04–0.08/GB out (Sweden Central); SSH tunnel + API calls only | **< $1** |
| VNet / NSG / NIC / role assignment | No charge | **$0** |

## Cost control

The VM dominates the fixed bill, so that is where the leverage is.

| Lever | Saves | Trade-off |
|---|---|---|
| **`az vm deallocate` when idle** | **~$142/mo** at 8 h/wk use | IP is retained (still $3.65/mo); disk + Foundry keep billing. Stops compute charges entirely |
| 1-year reserved instance | ~$57/mo ($148.92 → ~$92) | Upfront commitment; only worth it for sustained use |
| Reduce `foundryCapacity` | $0 fixed | It is a rate limit — lowering it only throttles throughput, it does not reduce a fixed cost |
| Delete the resource group | Everything | Destroys the VM **and** backups unless you have exported them |

**Deallocating is the highest-value habit here.** A test box that is only exercised a few hours a
week should not pay for 730 hours:

```azurecli
az vm deallocate --resource-group <rg> --name <vm>   # stop compute billing
az vm start     --resource-group <rg> --name <vm>   # resume
```

`deallocate` (not `stop`) is what stops the compute meter. Backups in the storage account and the
data disk continue to bill either way — that is intended, since the data disk survives rebuilds (D-09).

## What this document does not cover

- **Region differences.** All figures are `swedencentral`. `Standard_D4s_v5` ranges from $0.192/hr
  (East US) to $0.398/hr (Brazil Southeast) — a 2× spread on the largest line item.
- **ARTEX images.** Pulled from GHCR, free. No registry cost.
- **Currency and tax.** USD list prices, excluding VAT and local tax.
- **Accumulating cost of a forgotten deployment.** Nothing in this repo auto-deletes. An
  unattended resource group bills indefinitely. If you stop testing, deallocate or delete.

## Reproducing these numbers

The figures come from the **public** Azure Retail Prices API, which needs no subscription and
performs no mutating calls:

```
https://prices.azure.com/api/retail/prices?$filter=armRegionName eq 'swedencentral' and <meter>
```

Re-query rather than trusting this table — prices move, and the API is authoritative.