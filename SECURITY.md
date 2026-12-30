# Security policy

This file is the **vulnerability-disclosure policy** for this repository. The hardening
design of the *deployed system* (VM, containers, IMDS isolation, secret handling) is a
different document: [docs/SECURITY.md](docs/SECURITY.md).

## Reporting a vulnerability

**Please do not open a public issue for a security vulnerability.**

Use GitHub's private vulnerability reporting: open the **Security** tab of this repository
and choose **"Report a vulnerability"**. That keeps the report, any proof of concept, and
the triage history private until a fix is available.

If private vulnerability reporting is not available for a fork or mirror, contact the
repository owner through their GitHub profile. No email address is published for this
purpose — this repo deliberately contains no personal contact details.

## What is in scope

This repository contains the Bicep template, operator scripts, VM bootstrap scripts, and
documentation for deploying [ARTEX](https://github.com/BaaRai/ARTEX) to **your own** Azure
subscription. It contains **no ARTEX application code** and no running service.

- **In scope:** anything in this repo — the Bicep template, `scripts/`, `infra/cloud-init.yml`,
  CI workflows, and the docs — that could compromise a deployment built from it (e.g. a
  secret-handling flaw, an over-broad IAM grant, an escape hatch in the hardening, a
  compromised build/publish path such as the generated `infra/main.json` or the `template`
  release asset).
- **Out of scope:** vulnerabilities in ARTEX itself (the application and its Docker images).
  Report those upstream at <https://github.com/BaaRai/ARTEX>. Also out of scope: findings
  that require the reporter to already control the Azure subscription or the VM.

## What this repository deliberately does *not* do

- It stores **no secrets** — `sshPublicKey` and all application secrets are supplied at
  deploy time and live only in your Key Vault (D-06, D-19b, D-38).
- Its only CI workflow with write access, `publish-template.yml`, performs offline Bicep
  compilation, commits the generated ARM template (`infra/main.json`) back to the repo, and
  publishes it as a release asset (D-30, D-43). There is no deployment CI (D-33).

## Handling a report

Reports are triaged on a best-effort basis. Because this is a single-maintainer repo with
no SLA, please allow reasonable time before publicising. Coordinated disclosure after a fix
is shipped is appreciated; immediate public disclosure of an unpatched flaw is not.