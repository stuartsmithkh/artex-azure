#!/usr/bin/env bash
# ARTEX VM bootstrap (RUNBOOK section 1.3).
#
# Runs ONCE per VM as root, from the streamed scripts tree:
#   sudo bash /srv/artex/src/bootstrap.sh -Suffix <suffix> -Tag <tag>
# The whole repo scripts/ tree is streamed there as a tarball over SSH stdin
# (D-19a/D-26c) — never scp'd, never run from a streamed copy afterwards.
#
# Idempotent: safe to re-run (e.g. after restoring from backup, RUNBOOK 2.4).
# It refreshes deploy.sh/backup.sh/pins.txt on every run (D-26c), rewrites
# .env from Key Vault (secrets are never regenerated — D-06), and never
# deletes data, keys, or blobs.
#
# Validated offline only (bash -n); no Azure-mutating calls in this script —
# it only READS Key Vault secrets via the VM managed identity.

set -euo pipefail

REPO_URL="https://github.com/BaaRai/ARTEX.git"
DEFAULT_TAG="v0.7.2"
DEFAULT_PREFIX="artex"
BACKUP_CONTAINER="artex-backups"   # fixed in main.bicep; MI role is scoped here
HEALTH_URL="http://127.0.0.1:8787/api/health"
READY_URL="http://127.0.0.1:8787/api/ready"

usage() {
  cat >&2 <<EOF
Usage: sudo bash $(basename "$0") -Suffix <suffix> [-Tag <tag>] [-Prefix <prefix>]

  -Suffix  Required. Resource suffix used at provisioning (1-15 chars,
          lowercase letters/digits; matches infra/main.bicepparam).
  -Tag     ARTEX release tag to deploy (default: ${DEFAULT_TAG}).
  -Prefix  Resource name prefix used at provisioning (default: ${DEFAULT_PREFIX}).
EOF
  exit 2
}

SUFFIX=""
TAG="$DEFAULT_TAG"
PREFIX="$DEFAULT_PREFIX"

# Consume a flag plus its value. A trailing flag with no value is a usage
# error, not a silent `shift` failure (which under `set -e` exits 1 with no
# message at all).
need_value() {
  local flag="$1"
  if [ $# -lt 2 ] || [ -z "$2" ]; then
    echo "ERROR: $flag requires a value." >&2
    usage
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    -Suffix) need_value "$@"; SUFFIX="$2"; shift 2 ;;
    -Tag)    need_value "$@"; TAG="$2";    shift 2 ;;
    -Prefix) need_value "$@"; PREFIX="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage ;;
  esac
done

if [ -z "$SUFFIX" ]; then
  echo "ERROR: -Suffix is required (the resourceSuffix used at provisioning)." >&2
  usage
fi
if [[ ! "$SUFFIX" =~ ^[a-z0-9]{1,15}$ ]]; then
  echo "ERROR: -Suffix must be 1-15 characters: lowercase letters and digits only (got '$SUFFIX')." >&2
  echo "       This must match the resourceSuffix used when the VM was provisioned (D-28)." >&2
  exit 2
fi
# Same character rules as the Bicep naming vars (storage '<prefix>st<suffix>' etc.
# are lowercase-alphanumeric); fail fast here rather than with a confusing
# "Could not read secret" error from a Key Vault name that can never exist.
if [[ ! "$PREFIX" =~ ^[a-z0-9]{1,15}$ ]]; then
  echo "ERROR: -Prefix must be 1-15 characters: lowercase letters and digits only (got '$PREFIX')." >&2
  echo "       This must match the 'prefix' used when the infrastructure was provisioned." >&2
  exit 2
fi
if [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: -Tag must look like vMAJOR.MINOR.PATCH with the leading v (D-22), got '$TAG'." >&2
  exit 2
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: bootstrap must run as root (sudo). It writes /srv/artex and installs cron." >&2
  exit 1
fi

# Resource names (must match infra/main.bicep: kvName, storageName).
KV_VAULT="${PREFIX}-kv-${SUFFIX}"
STORAGE_ACCOUNT="${PREFIX}st${SUFFIX}"
BASE="/srv/artex"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { echo "[bootstrap $(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------- directories
log "Creating directory layout under ${BASE}."
install -d -m 755 -o artex -g artex \
  "$BASE" "$BASE/app" "$BASE/data" "$BASE/data/pgdata" "$BASE/keys" \
  "$BASE/overrides" "$BASE/backups" "$BASE/src"
# data/pgdata and keys are written by the root-run panel container; artex owns
# the top-level dirs so cron/user work is possible.
chown root:root "$BASE/data/pgdata"
chmod 700 "$BASE/keys"

# ---------------------------------------------------------------- ARTEX clone
if [ -d "$BASE/app/.git" ]; then
  log "ARTEX clone exists — fetching tag $TAG (idempotent refresh)."
  # Explicit refspec, not `tag <name>`: a shallow clone has no remote-tracking
  # refs for tags, and git rejects the `tag X` form against a bare refspec
  # ("fatal: invalid refspec"). This is the same form deploy.sh uses.
  git -C "$BASE/app" fetch --depth 1 --tags origin "refs/tags/$TAG:refs/tags/$TAG" \
    || die "git fetch of tag $TAG failed in $BASE/app."
  git -C "$BASE/app" checkout --force "$TAG" \
    || die "git checkout $TAG failed in $BASE/app."
else
  log "Cloning $REPO_URL at tag $TAG into $BASE/app."
  rm -rf "$BASE/app"
  git clone --depth 1 --branch "$TAG" "$REPO_URL" "$BASE/app" \
    || die "git clone of tag $TAG failed. Check the tag exists upstream."
fi
chown -R artex:artex "$BASE/app"

# ------------------------------------------------------------ Key Vault fetch
command -v az >/dev/null 2>&1 || die "Azure CLI (az) not found on this VM."
log "Logging in to Azure CLI via the VM managed identity (system-assigned)."
az login --identity --output none >/dev/null \
  || die "'az login --identity' failed — is the VM managed identity enabled and does it have Key Vault Secrets User on ${KV_VAULT}?"

get_secret() { # get_secret <kv-name> -> value on stdout
  local v
  v="$(az keyvault secret show --vault-name "$KV_VAULT" --name "$1" --query value -o tsv 2>/dev/null)" \
    || die "Could not read secret '$1' from Key Vault '${KV_VAULT}'. Did setup-secrets.ps1 run?"
  [ -n "$v" ] || die "Secret '$1' in '${KV_VAULT}' is empty."
  printf '%s' "$v"
}

log "Writing ${BASE}/.env from Key Vault (0600, artex:artex)."
# The staging file holds six plaintext secrets. Clean it up on EVERY exit path —
# a die() part-way through the block below must not leave them in /tmp.
ENV_TMP="$(mktemp)"
trap '[ -n "${ENV_TMP:-}" ] && rm -f "$ENV_TMP" || true' EXIT
{
  echo "# Managed by bootstrap.sh from Key Vault '${KV_VAULT}' — do not edit by hand."
  echo "# Re-running bootstrap rewrites this file; secrets themselves are never regenerated (D-06)."
  echo "POSTGRES_PASSWORD=$(get_secret artex-pg-password)"
  echo "ARTEX_RUNNER_TOKEN=$(get_secret artex-runner-token)"
  echo "ARTEX_SECRET_KEY=$(get_secret artex-secret-key)"
  # Foundry / Azure AI layer (D-20).
  echo "OPENAI_API_KEY=$(get_secret artex-foundry-key)"
  echo "ARTEX_LLM_BASE_URL=$(get_secret artex-foundry-endpoint)"
  echo "ARTEX_LLM_MODEL=$(get_secret artex-foundry-model)"
  echo "ARTEX_LLM_PROVIDER=openai"
  echo "ARTEX_IMAGE_TAG=${TAG}"
} > "$ENV_TMP"
install -m 600 -o artex -g artex "$ENV_TMP" "$BASE/.env"
# ENV_TMP is removed by the EXIT trap above on every path, including die().

# ------------------------------------------------- naming conf for backup.sh
# .env stays pure compose input; deployment names backup.sh cannot derive go
# here (the MI cannot list vaults/storage accounts — D-28).
log "Writing ${BASE}/artex.conf (deployment names for backup.sh)."
cat > "$BASE/artex.conf" <<EOF
# Managed by bootstrap.sh — resource names for this deployment (D-28).
PREFIX='${PREFIX}'
SUFFIX='${SUFFIX}'
KV_VAULT='${KV_VAULT}'
STORAGE_ACCOUNT='${STORAGE_ACCOUNT}'
BACKUP_CONTAINER='${BACKUP_CONTAINER}'
EOF
chmod 644 "$BASE/artex.conf"

# ------------------------------------------------------------ compose override
log "Writing ${BASE}/overrides/pgdata-path.yml (pins pgdata onto the data disk)."
cat > "$BASE/overrides/pgdata-path.yml" <<'EOF'
# Generated by bootstrap.sh — NOT repo-shipped (D-25/ARCHITECTURE).
# 1) Redefine the named pgdata volume as a bind onto /srv/artex/data/pgdata
#    (the data disk). Redefining the NAMED volume merges cleanly; swapping the
#    service volume would double-mount.
# 2) Bind-mount the skills directory from the clone into the panel container
#    (the ghcr compose file does not mount it; Dockerfile bakes the same
#    skills, so this matches built-in behaviour).
volumes:
  pgdata:
    driver: local
    driver_opts:
      type: none
      o: bind
      device: /srv/artex/data/pgdata
services:
  artex:
    volumes:
      - /srv/artex/app/skills:/app/skills
EOF
chown artex:artex "$BASE/overrides/pgdata-path.yml"

# ---------------------------------------------------- install VM-side scripts
# Refresh deploy.sh/backup.sh/pins.txt on every bootstrap run (D-26c).
log "Installing deploy.sh, backup.sh and pins.txt from ${SCRIPT_DIR} into ${BASE}."
for f in deploy.sh backup.sh pins.txt; do
  [ -f "$SCRIPT_DIR/$f" ] || die "Missing ${SCRIPT_DIR}/$f — was the scripts tree streamed completely?"
  install -m 755 -o artex -g artex "$SCRIPT_DIR/$f" "$BASE/$f"
done

# ---------------------------------------------------------------- nightly cron
log "Installing nightly backup cron (03:30 as artex, RUNBOOK 2.3)."
cat > /etc/cron.d/artex-backup <<EOF
# Managed by bootstrap.sh — ARTEX nightly backup as artex (RUNBOOK 2.3).
# Failures write /srv/artex/backups/backup.failed (checked manually).
30 3 * * * artex /srv/artex/backup.sh >> /srv/artex/backups/backup.log 2>&1
EOF
chmod 644 /etc/cron.d/artex-backup
chown root:root /etc/cron.d/artex-backup

# Rotate the cron redirect log so it cannot grow without bound
# (cron's >> redirection has no size cap of its own).
log "Installing logrotate config for ${BASE}/backups/backup.log."
install -d -m 755 /etc/logrotate.d
cat > /etc/logrotate.d/artex-backup <<EOF
# Managed by bootstrap.sh — cap the nightly backup cron log.
${BASE}/backups/backup.log {
    weekly
    maxsize 10M
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
EOF
chmod 644 /etc/logrotate.d/artex-backup
chown root:root /etc/logrotate.d/artex-backup

# --------------------------------------------------------------- start stack
# Validated invocation: project-directory + env-file + ghcr compose file ONLY
# (upstream docker-compose.yml is the alternative source-build file, not a
# base — merging both breaks skills mounts and .env loading).
compose() {
  docker compose --project-directory "$BASE" --env-file "$BASE/.env" \
    --file "$BASE/app/docker-compose.ghcr.yml" \
    --file "$BASE/overrides/pgdata-path.yml" "$@"
}

log "Validating compose configuration."
compose config >/dev/null || die "docker compose config failed — inspect with: $ compose config"

log "Starting the stack (docker compose up -d)."
compose up -d || die "docker compose up -d failed."

# -------------------------------------------------------------- health-check
log "Waiting for the ARTEX panel health endpoint: ${HEALTH_URL}"
ok=0
for i in $(seq 1 60); do
  if curl -fsS --max-time 5 "$HEALTH_URL" >/dev/null 2>&1; then ok=1; break; fi
  sleep 5
done
if [ "$ok" -ne 1 ]; then
  echo "ERROR: panel health check (${HEALTH_URL}) did not pass after 5 minutes." >&2
  echo "       Inspect with: sudo docker compose --project-directory ${BASE} --env-file ${BASE}/.env \\" >&2
  echo "         --file ${BASE}/app/docker-compose.ghcr.yml --file ${BASE}/overrides/pgdata-path.yml ps" >&2
  echo "       and: sudo docker compose ... logs artex" >&2
  exit 1
fi
log "Panel is healthy. Final readiness check: ${READY_URL}"
curl -fsS --max-time 10 "$READY_URL" >/dev/null \
  || log "WARNING: /api/ready not green yet — the stack is up; it may still be initialising."

log "Bootstrap complete."
log "Next: open the panel through the SSH tunnel (RUNBOOK 1.4) and check backup status with a manual run of /srv/artex/backup.sh."