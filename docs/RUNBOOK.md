# Runbook

All operating procedures for the ARTEX-on-Azure deployment. Assumes the repo is cloned
locally and `az` (plus `gh`, only for the optional GitHub layer) are authenticated.

Resource names assume prefix `artex` and the `resourceSuffix` from your `main.bicepparam`
(D-28 — adjust both to match): RG `artex-rg`, VM `artex-vm`, KV `artex-kv-<suffix>`, storage
`artexst<suffix>`, NSG `artex-nsg`, Foundry account `artexai<suffix>`.

## 1. One-time setup

### 1.1 Provision infrastructure

```powershell
# 0. Verify the default Foundry model exists in your region (D-27) — model
#    availability is region-dependent; change foundryModelName in
#    infra/main.bicepparam if not:
az cognitiveservices model list --location swedencentral -o table

# 0b. Check quota headroom for DataZoneStandard (capacity 550 = 550k TPM, D-41):
az cognitiveservices usage list --location swedencentral -o table

# 0c. Set a unique resource suffix (D-28) BEFORE reviewing/applying: the storage, Key
#     Vault and Foundry names are globally unique in Azure, so the default 'env' may
#     already be taken. Edit resourceSuffix in infra/main.bicepparam (1-15 lowercase
#     letters/digits) and keep it stable — redeploys must reuse it (idempotency).

# Review the plan first (no changes made):
pwsh scripts/deploy-azure.ps1 -Action what-if

# Then apply:
pwsh scripts/deploy-azure.ps1 -Action apply
```

(There is no CI deployment path — the CLI or the portal button are the only two
ways to deploy; see §1.5 and D-33.)

Set the SSH public key beforehand via `$env:ARTEX_SSH_PUBKEY`, or paste it when prompted.
The public key is **never committed**: `deploy-azure.ps1` passes it to Bicep as the
`sshPublicKey` parameter at deploy time, and `main.bicepparam` never stores it.
If you don't have a key yet:

```powershell
ssh-keygen -t ed25519 -f $HOME\.ssh\artex_azure -C "artex-operator"
```

### 1.2 Generate and store app secrets

**After provisioning** (the vault and the Foundry account exist in Bicep; the VM MI's
per-secret read assignments are created by the script, D-31):

```powershell
pwsh scripts/setup-secrets.ps1
```

First, the script ensures **you** (the caller) hold *Key Vault Secrets Officer* on the vault
— idempotently (D-37). A freshly deployed vault has no data-plane role assignments at all (the
template grants only the VM MI per-secret read access, D-11/D-15), and subscription-level
Owner does **not** imply Key Vault data-plane access. Creating that assignment requires
Owner or User Access Administrator; without it the script prints the exact command for an
administrator to run.

Then it generates `artex-pg-password`, `artex-runner-token`, `artex-secret-key` (only where not
already present; the secret key is hex-encoded — D-38), stores them in Key Vault, and
**prints each one exactly once**. It also
fetches the Azure AI Foundry values into the vault (D-20): `artex-foundry-key` (account key,
printed once), `artex-foundry-endpoint` and `artex-foundry-model` (non-secret config).

> **MANDATORY: copy all printed secrets into your password manager now.**
> Key Vault loss = secret loss. This is the only off-platform copy that exists.

### 1.3 Open SSH and bootstrap the app

```powershell
# Allow your current IP for SSH:
pwsh scripts/allow-ip.ps1

# Find the VM IP:
az vm list-ip-addresses -g artex-rg -n artex-vm -o tsv

# Stream the whole scripts/ tree to the VM over SSH stdin (tarball — no /tmp copies,
# D-19a), then run bootstrap from it. Bootstrap clones ARTEX, materialises .env from KV,
# installs deploy.sh/backup.sh/pins.txt + the nightly cron, and brings the stack up:
tar -C scripts -czf - . | ssh artex@<vm-ip> "sudo mkdir -p /srv/artex/src && sudo tar -xzf - -C /srv/artex/src && sudo bash /srv/artex/src/bootstrap.sh -Suffix <suffix> -Tag <tag>"
```

Streaming over stdin avoids world-writable `/tmp` copies of sudo-executed scripts entirely.
Bootstrap installs `deploy.sh`/`backup.sh`/`pins.txt` from the streamed tree (`/srv/artex/src/`)
into `/srv/artex/` — **refreshing the installed copies on every run** (D-26c) — writes
`/srv/artex/artex.conf` (resource names for backup.sh, D-29) and the pgdata-path override,
and sets up the cron. The
installed copies are what day-to-day updates and `az vm run-command` run (D-26c); a streamed
repo copy is never the execution target.

The default `-Tag` is the last verified ARTEX release (**`v0.7.2`** as of 2026-12-30, verified
against upstream — note the leading `v`, D-22); override to pin a specific one. `-Suffix` must be
the **same** `resourceSuffix` you set in `infra/main.bicepparam` (D-28) — bootstrap rebuilds the
Key Vault name `artex-kv-<suffix>` from it on the VM (the VM identity cannot discover it). Bootstrap
materialises `/srv/artex/.env` from KV including the four Azure AI Foundry / LLM vars (D-20).

### 1.4 Verify

1. **IMDS isolation (critical — do this before any real use):**

   ```bash
   ssh artex@<vm-ip>
   # image pinned by digest (curlimages/curl latest @ 2026-12-09) — do not use :latest
   docker run --rm curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c \
     --max-time 5 http://169.254.169.254/metadata/instance?api-version=2021-02-01
   docker run --rm curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c \
     --max-time 5 http://168.63.129.16/machine?format=json
   ```

   Both must **time out**. If either returns data, the container isolation failed — do not
   use the system; check the iptables rules (`sudo iptables -L DOCKER-USER -n`) and the
   `artex-imds-isolation` systemd unit that re-asserts them on every boot.

   **Scope of this test:** it proves *worker-container* escape is blocked (bridge networks).
   It does not test the `docker.sock` path — a compromised panel/runner could start a
   `--network host` container that reaches IMDS regardless of these rules. That trust
   boundary is documented in SECURITY.md ("Trust boundary") and managed operationally.

2. **Console reachable via tunnel:**

   ```powershell
   ssh -L 8787:127.0.0.1:8787 artex@<vm-ip>
   ```

   Browse `http://localhost:8787`, complete first-run setup.

3. **Scan egress:** run a minimal ARTEX task against a harmless target you control; confirm
   traffic leaves and results land in the console. (If containers have **no** egress at all,
   suspect the ufw FORWARD policy — `DEFAULT_FORWARD_POLICY` must be `ACCEPT`, D-26f.)

4. **MI backup upload:** run `sudo /srv/artex/backup.sh` manually; confirm a new blob prefix
   appears and the exit code is 0.

5. **VM agent + host firewall (D-26b):** `sudo ufw status numbered` shows rules for
   `22/tcp` **and** `168.63.129.0/24`; then, from the operator machine, confirm the
   run-command channel works with the NSG closed:

   ```powershell
   az vm run-command invoke -g artex-rg -n artex-vm --command-id RunShellScript --scripts "echo agent-ok"
   ```

   The output contains `agent-ok`. If it hangs or fails, the fabric path is broken — check
   the NSG fabric rule and the ufw rule. Do not proceed until this passes.

### 1.5 There is no CI deploy path — by design

**This repository has exactly one workflow with write access:**
`publish-template.yml`, which compiles `infra/main.bicep` → `infra/main.json`, commits it
back to `main` (the README "Deploy to Azure" button's source — D-43), and uploads it as the
`template` release asset (provenance — D-30). It has **no Azure access** — `GITHUB_TOKEN`
with `contents: write`, no OIDC, no repo secrets. (`lint.yml`, D-39, is the other workflow —
read-only and lint-only.)

There is deliberately **no deployment workflow**. Deployment happens by one of two paths:

| Path | Entry point |
|---|---|
| **CLI** | `pwsh scripts/deploy-azure.ps1 -Action apply` (§1.1), then §1.2–1.4 |
| **Portal button** | README "Deploy to Azure", then §1.2–1.4 |

Both produce identical infrastructure. A CI deploy layer was considered and rejected
(**D-33**): it would require an Entra app registration, an OIDC federated credential, and
repo secrets — a standing credential surface whose only purpose is automated deploys — for a
single-VM setup that the CLI and the button already cover. D-10 anticipated this ("the local
path must be proven and complete first; CI is a convenience, not a requirement"); the local
path is now proven, so the convenience is not wanted.

**Consequence:** there are no `AZURE_CLIENT_ID` / `AZURE_TENANT_ID` /
`AZURE_SUBSCRIPTION_ID` / `ARTEX_SSH_PUBKEY` GitHub repo secrets to configure, no
`production` environment with required reviewers (D-23 has no remaining subject), and no
`scripts/setup-github.ps1` to run. Nothing in this runbook depends on any of them.

### 1.6 Publish the portal template (optional)

The README "Deploy to Azure" button fetches a compiled ARM template from
`raw.githubusercontent.com/.../main/infra/main.json` — the portal's browser-side fetch needs
CORS headers, which GitHub release-asset downloads lack (D-43). Bicep stays the source of
truth; `infra/main.json` is generated, committed, and never hand-edited. A copy is also
published as the `template` release asset for provenance (D-30).

- **Automatic:** `.github/workflows/publish-template.yml` runs on every push to `main` that
  touches `infra/main.bicep` **or** `infra/cloud-init.yml` (and on manual dispatch). It
  compiles with `az bicep build` (offline — no Azure login, no secrets), **commits
  `infra/main.json` back to `main`**, and uploads it to the release.
- **Manual (human path):** after any `infra/main.bicep` change, or if the workflow hasn't run:

```powershell
pwsh scripts/publish-template.ps1        # derives owner/name from origin; -Repo to override
```

Requires `gh auth login`. It regenerates `infra/main.json` in place and replaces the release
asset; **commit and push `infra/main.json`** so the button serves the new template.

> The button only resolves for anonymous portal fetches once the repository is **public** and
> `infra/main.json` is committed (D-43). Until then, the CLI Quick start (§1.1) is the
> supported path.

### 1.7 First pen-test task (gpt-6-luna)

The first live task against a target validates the whole chain: profile → engine → Foundry →
agent loop. Two gpt-6-luna quirks in ARTEX **v0.7.2** must be handled or the task fails
(D-42); both were root-caused on 2026-12-30.

**1. Create the LLM profile (System → LLM in the panel):**

- Format `openai`, base URL `https://<foundry-account>.services.ai.azure.com/openai/v1`,
  model `gpt-6-luna`, API key = the `artex-foundry-key` secret.
- **Cap field must be `max_completion_tokens`, not `max_tokens`.** gpt-6-luna rejects
  `max_tokens` with a 400; the profile's token-cap field name is what ARTEX sends.
- Set the profile as default.

**2. Set `reasoning_effort` to `none` via the database — the UI cannot do it.**

The v0.7.2 "Thinking effort" dropdown offers only `Not sent (default) | low | medium | high |
xhigh | max` — there is **no `none` option**, and the binary has no gpt-6-luna auto-detect.
With `reasoning_effort` empty, gpt-6-luna returns **400** for any request carrying function
tools: *"Function tools with reasoning_effort are not supported for gpt-6-luna … To use
function tools, use /v1/responses or set reasoning_effort to 'none'."* The agent loop is
entirely tool-calling, so an empty value means every task fails at the first LLM call.

```bash
# On the VM. chr() concatenation avoids quoting hazards over ssh; see D-42.
sudo docker exec artex-postgres-1 psql -U artex -d artex -c \
  "UPDATE llm_profiles SET reasoning_effort = chr(110)||chr(111)||chr(110)||chr(101) WHERE id = 1"
sudo docker restart artex-artex-1
```

Verify in `sudo docker logs artex-artex-1 --tail 20`: `[engine] built provider for LLM
profile 1`, `LLM configured from DB`, health endpoint 200.

**3. Never press Save on the LLM profile form afterwards.** Any save writes the form's
value back — the dropdown cannot represent `none`, so it writes `''` and silently
re-breaks tool-calling. If a task starts failing with the 400 above after someone touched
the profile page, re-apply step 2 and restart. (Upstream `main` has a gpt-6-luna tooltip
documenting this; v0.7.2 does not.)

**4. Approve the task scope; note the egress warning.** Creating a task produces a scope row
that must be operator-approved in the panel. A warning like *"sandbox egress empty … every
connection from the sandbox will be denied"* is informational: if agent commands later fail
with **connection-denied** errors (not LLM errors), enable the egress overlay for the scope.

**5. Watch for 429s.** A burst of `429 rate_limit_exceeded` ("exceeded token rate limit")
means the deployment's TPM quota is exhausted — raise `foundryCapacity` (D-41) or reduce
ARTEX concurrency. The engine's circuit breaker trips on 429s and intent retries are
exhausted; start a **fresh task** rather than retrying a failed one.

**Symptom → cause → fix:**

| Symptom | Cause | Fix |
|---|---|---|
| 400 mentioning `max_tokens` | profile Cap field is `max_tokens` | set Cap to `max_completion_tokens` (§1.7 step 1) |
| 400 "Function tools with reasoning_effort are not supported" | `reasoning_effort` is `''` (a profile save reset it) | re-apply step 2, restart panel |
| 429 `rate_limit_exceeded`, breaker tripped | TPM quota exhausted | raise capacity (D-41) or cut concurrency; new task |
| 401 from the endpoint | stale `artex-foundry-key` after key renewal | rotate per §2.6 step 4 |
| connection-denied in agent commands | sandbox egress empty | enable the egress overlay for the scope |

## 2. Day-2 operations

### 2.1 SSH access

```powershell
pwsh scripts/allow-ip.ps1            # open SSH for your current IP (prints the full
                                     # list of open tmp-ssh-* rules when done)
# ... work ...
pwsh scripts/allow-ip.ps1 -Remove   # close it again
```

If your IP changes, re-run `allow-ip.ps1` (it sweeps the stale rule automatically).
If the **VM's** IP changed (rebuild/restart), re-query it with `az vm list-ip-addresses`.

**Multiple operators.** An auto-detect run sweeps every `tmp-ssh-*` rule whose source is
not the caller's IP — including another operator's. With more than one operator, grant
and revoke by name with `-IpAddress` (it skips the sweep):

```powershell
pwsh scripts/allow-ip.ps1 -IpAddress 203.0.113.5           # grant a specific operator/IP
pwsh scripts/allow-ip.ps1 -IpAddress 203.0.113.5 -Remove   # revoke it
```

Rules are created at the lowest free NSG priority >= 300 (D-40), so several can coexist.
The NSG rule and the `authorized_keys` entry are **separate grants** — a new operator
needs both, and revoking one alone leaves the other half open.

### 2.2 Update ARTEX

Bump the pinned tag in **two** places — the `-Tag` default in `scripts/bootstrap.sh` /
`scripts/deploy.sh`, **and** the new tag → digest in `scripts/pins.txt` (resolved via
`docker buildx imagetools inspect ghcr.io/baarai/artex:<new-tag>` — D-26a). Tags carry the `v`
prefix (e.g. `v0.7.3`, D-22). There is no CI workflow to update (D-33). Then:

```powershell
# Via run-command (works with closed NSG — no inbound path needed). This runs the
# INSTALLED /srv/artex/deploy.sh — never a streamed repo copy (D-26c):
az vm run-command invoke -g artex-rg -n artex-vm `
  --command-id RunShellScript `
  --scripts "sudo /srv/artex/deploy.sh <tag>"
```

Or SSH in and run `sudo /srv/artex/deploy.sh <tag>` (there is no CI deploy workflow — D-33).

`deploy.sh` is idempotent: fetch tag → checkout → **pull by digest (refuses unpinned tags —
D-26a)** → `up -d` → loopback health-check. It refuses to run before bootstrap and prints
instructions if so.

### 2.3 Backups

Nightly at 03:30 via cron as `artex`: `pg_dump -Fc` + tar of `data/` (excluding live
`pgdata`) **and `keys/`** → uploaded to `artex-backups` via managed identity as **three
blobs per run** under `artex-db/<ts>/`, where `<ts>` is the run timestamp in UTC
(e.g. `2026-12-30T033001Z`): `artex-db/<ts>/artex.dump`, `artex-db/<ts>/artex.keys.tar`,
`artex-db/<ts>/artex.data.tar` → verified (HTTP 200 + size) → local staging deleted. The
`artex-db/` top level is not cosmetic: it is the container lifecycle policy's `prefixMatch`,
and expiry is handled **solely** by that policy (14 days) — the VM MI's custom *Storage
Backup Writer* role has **no delete permission**, so a compromised VM cannot destroy its own
backups. **If you ever change the upload prefix in `backup.sh`, change `prefixMatch` with
it**, or backups silently stop expiring. A failed upload writes
`/srv/artex/backups/backup.failed` and leaves staging intact for inspection.

**Detection is manual** — there is no alerting service in scope. Check the marker file during
any SSH session (accepted risk, SECURITY.md).

Check health:

```bash
ssh artex@<vm-ip>
ls -la /srv/artex/backups/            # staging must be empty after a successful run
cat /srv/artex/backups/backup.failed  # if this exists, last run failed
az storage blob list -c artex-backups --account-name <storage> --auth-mode login -o table
```

On failure: fix the cause (KV reachable? MI role intact? quota? disk space?) and re-run
`backup.sh` manually; it clears the marker on the next success. Old blobs expire on their own
via the lifecycle policy — no script action needed.

### 2.4 Restore

1. **Canonical path: a fresh VM (D-26d).** Provision per §1.1 — a new OS disk, and **do not
   reattach the original data disk**: the backup is self-sufficient (dump + `keys/` + `data/`
   tar). (Rebuilding in place *with* the data disk intact is a rollback to the live disk, not
   a restore — the disk already holds the database.)
2. Re-run `setup-secrets.ps1` only if the vault is new (it skips existing secrets); stream
   the scripts tree and bootstrap per §1.3 — this re-materialises `.env` from KV.
3. Restore the database and keys:

   ```bash
   # On the VM, as artex:
   mkdir -p /srv/artex/backups/restore && chmod 700 /srv/artex/backups/restore
   az storage blob download -c artex-backups -n artex-db/<ts>/artex.dump \
     --account-name <storage> --auth-mode login \
     -o /srv/artex/backups/restore/artex.dump
   chmod 600 /srv/artex/backups/restore/artex.dump
   az storage blob download -c artex-backups -n artex-db/<ts>/artex.keys.tar \
     --account-name <storage> --auth-mode login \
     -o /srv/artex/backups/restore/artex.keys.tar
   chmod 600 /srv/artex/backups/restore/artex.keys.tar
   # Extract keys into /srv/artex/keys/ with 0600 (ARTEX expects them there):
   install -d -m 700 /srv/artex/keys
   tar -xf /srv/artex/backups/restore/artex.keys.tar -C /srv/artex/keys
   find /srv/artex/keys -type f -exec chmod 600 {} +
   # Validated invocation (D-29): ghcr compose file ALONE (upstream's
   # docker-compose.yml is the alternative source-build file, not a base) plus
   # the bootstrap-written override. --project-directory/--env-file are
   # required: .env, data/ and keys/ live at /srv/artex, not in app/.
   docker compose --project-directory /srv/artex --env-file /srv/artex/.env \
     -f /srv/artex/app/docker-compose.ghcr.yml \
     -f /srv/artex/overrides/pgdata-path.yml up -d postgres
   # pg_restore reads the dump from STDIN — the container cannot see host paths
   # (D-25a). Do NOT pass a host path as an argument.
   docker compose --project-directory /srv/artex --env-file /srv/artex/.env \
     -f /srv/artex/app/docker-compose.ghcr.yml \
     -f /srv/artex/overrides/pgdata-path.yml \
     exec -T postgres pg_restore -U artex -d artex --clean --if-exists \
     < /srv/artex/backups/restore/artex.dump
   rm /srv/artex/backups/restore/artex.dump /srv/artex/backups/restore/artex.keys.tar
   ```

4. Restore the non-database state — the `data/` tar (traffic index, transcripts, task
   records; `pgdata` is excluded from it and already restored above):

   ```bash
   az storage blob download -c artex-backups -n artex-db/<ts>/artex.data.tar \
     --account-name <storage> --auth-mode login \
     -o /srv/artex/backups/restore/artex.data.tar
   chmod 600 /srv/artex/backups/restore/artex.data.tar
   tar -xf /srv/artex/backups/restore/artex.data.tar -C /srv/artex
   rm /srv/artex/backups/restore/artex.data.tar
   ```

5. Bring the full stack up with the same validated invocation (D-29), e.g.
   `sudo /srv/artex/deploy.sh` (redeploys the current tag) or the
   `docker compose --project-directory /srv/artex --env-file /srv/artex/.env -f .../docker-compose.ghcr.yml -f .../overrides/pgdata-path.yml up -d`
   form; verify login and that previously encrypted
   secrets decrypt (proves `keys/` is correct).
6. **Occasionally test this end-to-end** — an untested restore is not a backup.

### 2.5 Grow the data disk (online, no downtime)

The data disk is formatted **whole-disk** (`mkfs.ext4` with no partition table —
`infra/cloud-init.yml`), so there is no partition to grow: extend the ext4
filesystem directly.

```powershell
az disk update --name artex-datadisk -g artex-rg --size-gb 512
```

```bash
ssh artex@<vm-ip>

# Let the kernel see the new size before resizing the filesystem.
# Resolve the data disk the same way cloud-init does (LUN 0), then rescan it:
sudo sh -c 'echo 1 > /sys/block/$(basename "$(readlink -f /dev/disk/azure/scsi1/lun0)")/device/rescan'

# Whole-disk ext4 — resize2fs on the DISK, not on a partition.
sudo resize2fs "$(readlink -f /dev/disk/azure/scsi1/lun0)"

df -h /srv/artex
```

(`lsblk` will not show the new size until the rescan above. If the growth ever
fails with "device or resource busy" or the size looks unchanged, a reboot also
picks it up.)

The OS disk is a **different case**: it carries a partition table (`sda1`/`sda15`),
so it does need `growpart` on the partition first —
`az disk update --name <os-disk> --resource-group artex-rg --size-gb 256`, then
`sudo growpart /dev/sda <n>` and `sudo resize2fs /dev/sda<n>` (check `lsblk` for
the partition number), then the filesystem on top. Rarely needed.

### 2.6 Rotate a secret

1. Update the value in Key Vault — **never `--value`** (leaks into shell history and the
   process list; D-25b). Use a 0600 temp file or stdin:

   ```powershell
   # Option A: temp file (deleted immediately)
   $tmp = Join-Path $env:TEMP "kv-$(New-Guid).tmp"
   try {
       Set-Content -Path $tmp -Value "<new>" -NoNewline
       az keyvault secret set --vault-name <kv> --name artex-pg-password --file $tmp
   } finally { Remove-Item $tmp -Force }

   # Option B: stdin (pwsh 7.4+)
   "<new>" | az keyvault secret set --vault-name <kv> --name artex-pg-password
   ```

2. Re-materialise `.env` on the VM by re-running `bootstrap.sh` (it rewrites `.env` from KV
   on every run), then restart the affected services. `deploy.sh` does **not** refresh `.env`
   from KV — it only updates `ARTEX_IMAGE_TAG`.
3. For `artex-secret-key`: **do not rotate casually** — it protects DB-encrypted secrets.
   Rotate only with a documented plan; losing it loses those secrets.
4. **Foundry account key** (if renewed — e.g. after a suspected compromise):

   ```powershell
   az cognitiveservices account keys regenerate -g artex-rg -n <foundry> --key-name Key1
   # fetch the new key into a 0600 temp file, then:
   az keyvault secret set --vault-name <kv> --name artex-foundry-key --file <tmp>
   ```

   Then re-materialise `.env` on the VM (step 2) and restart the stack — `setup-secrets.ps1`
   skips existing secrets by design, so it will **not** self-heal a stale key (D-26e). A
   stale key shows up as 401s on LLM calls (troubleshooting table).

### 2.7 Rebuild the VM (data survives)

1. The data disk is independent: detach it before deleting the VM
   (`az vm disk detach`), or keep it and reattach to the new VM.
2. Re-provision: `pwsh scripts/deploy-azure.ps1 -Action apply` (or deploy only the VM).
3. Attach the data disk, mount `/srv/artex`, re-run bootstrap (`.env` re-materialised from
   KV; `keys/` untouched on disk).
4. Re-run `allow-ip.ps1` if the VM's IP changed. Verify §1.4 checks.

## 3. Destroy

**Confirm first:** (a) you have a current backup and can restore it, (b) the data is
disposable, (c) you understand Key Vault secrets will be lost unless copied elsewhere.

```powershell
az group delete -n artex-rg --yes
```

**Expect this command to report a failure on the Key Vault — that is intentional.** The vault
has purge protection, which blocks deletion of the vault (and its secrets) before the 90-day
retention elapses. Everything else in the group is deleted; the vault remains in the group in
a protected state, recoverable by an Entra admin for 90 days. This also means a mistaken
destroy is not instantly fatal. To delete the vault for real, wait out the 90 days or remove
purge protection first (only if you are certain).

**Orphans that survive `az group delete`** (D-26g): the custom *Storage Backup Writer* role
definition is **subscription-scoped** and stays behind (harmless — remove with
`az role definition delete` if desired). The 90-day purged vault also still bills for
retained secrets.

## 4. Troubleshooting

| Symptom | First checks |
|---|---|
| Console unreachable via tunnel | `allow-ip.ps1` run for your current IP? `az vm list-ip-addresses` current? `sudo ss -tlnp \| grep 8787` shows `127.0.0.1:8787`? `docker compose ps` all healthy? |
| `deploy.sh` refuses to run | Bootstrap never completed — run §1.3 |
| Bootstrap fails fetching secrets | VM MI has *Key Vault Secrets User*? (`az role assignment list --scope <kv-scope>`); KV reachable (outbound NSG); secrets exist (`az keyvault secret list --vault-name <kv>`) |
| `setup-secrets.ps1` failed after storing a secret (value never printed) | The value IS in the vault — re-run the script (it skips existing secrets and never regenerates), then read it back once: `az keyvault secret show --vault-name <kv> --name <secret> --query value -o tsv` (needs *Key Vault Secrets Officer*, which §1.2 grants). Copy to your password manager immediately |
| IMDS test from container **succeeds** | **Stop.** Container isolation failed — inspect `sudo iptables -L DOCKER-USER -n` and the FORWARD chain; check `systemctl status artex-imds-isolation` (the unit re-asserts the drops on every boot); re-run cloud-init rules if the unit is missing |
| Rules vanished after a reboot | The `artex-imds-isolation` systemd unit should have re-applied them; check `journalctl -u artex-imds-isolation`. If the unit is gone, the VM was mutated outside Bicep — re-provision or reinstall the unit manually |
| Backup fails | `cat /srv/artex/backups/backup.failed`; MI role assignment intact (`az role assignment list --scope <storage-scope>`); `az storage blob list ... --auth-mode login` works from the VM; disk space in staging. Note: blob **deletion** is lifecycle-policy-only — the MI role has no delete, so "permission denied" on delete attempts is expected, not a bug |
| Restore: secrets don't decrypt | Wrong/missing `keys/` tar — the dump without `keys/secret.key` is unrecoverable for encrypted fields |
| LLM calls fail / model errors | `.env` has the four Foundry vars? (`sudo grep ARTEX_LLM /srv/artex/.env` + `OPENAI_API_KEY`); **401s specifically → stale `artex-foundry-key` after a key renewal — rotate per §2.6 step 4**; **429s → TPM rate limit hit (`foundryCapacity` 550 = 550k TPM, D-41) — raise the parameter or reduce ARTEX concurrency; 400s on agent prompts → content-filter policy (`raiPolicyName`) rejecting the prompt**; KV secrets exist (`az keyvault secret list --vault-name <kv>`); Foundry deployment exists and the model is available in the region (`az cognitiveservices account deployment list -g artex-rg --account-name <foundry>`); check panel logs for 4xx/5xx from the endpoint |
| NSG rule left open | `pwsh scripts/allow-ip.ps1 -Remove`; list with `az network nsg rule list -g artex-rg --nsg-name artex-nsg -o table` (rules named `tmp-ssh-*`) |
| App logs | `docker compose -f ... logs -f artex runner postgres`; host: `journalctl -u cloud-final` for bootstrap issues |

Useful ARTEX docs upstream: `docs/OPS.md`, `docs/SANDBOX.md`, `docs/LANDLOCK.md`,
`docs/MCP-CONTAINERS.md`, `SECURITY.md` (in the ARTEX clone at `/srv/artex/app`).