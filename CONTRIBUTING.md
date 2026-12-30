# Contributing

Thanks for your interest. This is a small, design-first repository — read before you write.

## Read first, in this order

1. [README.md](README.md) — the public face and quick start.
2. [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — system design and the deployment model.
3. [docs/DECISIONS.md](docs/DECISIONS.md) — the decision log, **D-01 … D-43**. **Implement
   these; do not re-litigate them.**
4. [docs/SECURITY.md](docs/SECURITY.md) — hardening and secret-handling invariants.
5. [docs/RUNBOOK.md](docs/RUNBOOK.md) — the operating procedures the scripts support.

**The docs are the contract.** If implementation reality and the docs disagree, **flag it
in your PR** rather than silently changing the design.

## Making a decision

Every non-obvious choice gets an entry in `docs/DECISIONS.md`. New choices are **new**
entries (the next free number is listed at the top of the file's latest entry) — never
rewrite a past entry's rationale; a correction supersedes it with a new entry, so the
trail stays auditable.

## Hard rules

- **No secrets in the repo.** Ever. `sshPublicKey` is a required Bicep parameter with no
  default; secret values never appear as CLI arguments (D-19b) — they travel through 0600
  temp files or stdin.
- **Operator-side scripts are PowerShell** (must run under `pwsh`); **VM-side scripts are
  bash.** Keep that split.
- **Idempotency is a requirement.** Every script must be safe to re-run. Secrets are never
  regenerated once created.
- **`infra/main.json` is generated, never hand-edited.** It is the compiled ARM template
  the portal button fetches (D-43); regenerate it from `infra/main.bicep` with
  `az bicep build` (CI does this automatically) and commit the result — never edit the
  JSON by hand.
- **Never add a deploy workflow.** There is deliberately no deployment CI (D-33). A new
  decision to change that requires a new D-entry superseding D-33 *and* owner approval.
- `.gitattributes` forces `*.sh` and `pins.txt` to LF — keep it that way; the VM streams
  these files from a Windows checkout.

## CI

Two workflows exist (D-39):

- `lint.yml` — Bicep lint + PSScriptAnalyzer (fails on Error severity only; the Warning
  findings in `scripts/*.ps1` are deliberate, reviewed choices).
- `publish-template.yml` — compiles `infra/main.bicep` → `infra/main.json`, commits the
  result back to `main` (the portal button's source, D-43), and uploads it as the rolling
  `template` release asset (provenance). It triggers on changes to `infra/main.bicep`
  **or** `infra/cloud-init.yml` (both are template inputs).

## Before opening a pull request

Run the offline verification suite (none of it touches Azure):

```bash
az bicep build --file infra/main.bicep --outfile /tmp/main.json
bicep lint infra/main.bicep
for f in scripts/*.sh; do bash -n "$f" && echo "OK   $f"; done
python3 -c "import yaml; yaml.safe_load(open('infra/cloud-init.yml'))"
```

```powershell
Get-ChildItem scripts/*.ps1 | ForEach-Object {
  $e=$null; $t=$null
  [System.Management.Automation.Language.Parser]::ParseFile($_.FullName,[ref]$t,[ref]$e) | Out-Null
  if ($e.Count) { "FAIL $($_.Name)"; $e } else { "OK   $($_.Name)" }
}
```

Then audit: no secret values anywhere in the tree; `infra/main.json` is current with
`infra/main.bicep` (regenerate if in doubt, never hand-edit); docs ↔ file
cross-references agree (every artefact named in the docs, every doc artefact exists);
`backup.sh`'s upload prefix still matches the lifecycle policy's `prefixMatch` in
`infra/main.bicep`.

## Scope notes

- No Kubernetes, Terraform, Ansible, Bastion, or any Azure service beyond those listed in
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) → "Azure resources".
- If you change a default in `infra/main.bicep` (VM size, disk sizes, Foundry SKU/capacity),
  update [docs/COSTS.md](docs/COSTS.md) in the same change.
- Security vulnerabilities: see [SECURITY.md](SECURITY.md) — do not open a public issue.