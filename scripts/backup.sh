#!/usr/bin/env bash
# ARTEX backup (RUNBOOK section 2.3).
#
# Runs nightly at 03:30 via cron as `artex` (installed by bootstrap.sh) and
# can be run manually by artex or root.
#
# Produces THREE blobs per run under a timestamped prefix inside the lifecycle
# policy's 'artex-db/' prefix (RUNBOOK 2.3):
#   artex-db/<ts>/artex.dump       pg_dump -Fc of the database
#   artex-db/<ts>/artex.keys.tar   /srv/artex/keys (panel encryption keys)
#   artex-db/<ts>/artex.data.tar   /srv/artex/data (excluding live pgdata)
#
# Uploads via the VM managed identity (az ... --auth-mode login), verifies each
# blob exists with matching size, then deletes local staging. NO blob deletion
# anywhere — the MI role has no delete permission (D-16); expiry is the
# container lifecycle policy (14 days). On failure: write
# /srv/artex/backups/backup.failed, keep staging, exit non-zero; the marker is
# cleared on the next success.

set -euo pipefail

BASE="/srv/artex"
STAGING_ROOT="$BASE/backups"
MARKER="$STAGING_ROOT/backup.failed"
CONF="$BASE/artex.conf"

log() { echo "[backup $(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# artex is NOT in the docker group and data/keys files are root-owned (the
# panel container runs as root) — use sudo for docker + tar when not root.
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  SUDO="sudo"
fi

[ -f "$CONF" ] || die "Missing ${CONF} — bootstrap.sh has not run (or predates artex.conf)."
# shellcheck disable=SC1090
. "$CONF"   # PREFIX, SUFFIX, KV_VAULT, STORAGE_ACCOUNT, BACKUP_CONTAINER
: "${STORAGE_ACCOUNT:?artex.conf is missing STORAGE_ACCOUNT}"
: "${BACKUP_CONTAINER:?artex.conf is missing BACKUP_CONTAINER}"

compose() {
  $SUDO docker compose --project-directory "$BASE" --env-file "$BASE/.env" \
    --file "$BASE/app/docker-compose.ghcr.yml" \
    --file "$BASE/overrides/pgdata-path.yml" "$@"
}

# ------------------------------------------------------------------- staging
RUN_TS="$(date -u +%Y-%m-%dT%H%M%SZ)"
STAGING="$STAGING_ROOT/$RUN_TS"
rm -rf "$STAGING"
mkdir -p "$STAGING"
chown "$(id -un):$(id -gn)" "$STAGING" 2>/dev/null || true
# Clear any previous failure marker — a failure below rewrites it.
rm -f "$MARKER"

fail() { # fail <message> — keep staging for inspection, write marker, exit 1
  local msg="$1"
  echo "$msg" > "$MARKER"
  echo "ERROR: $msg" >&2
  echo "Staging kept for inspection: $STAGING" >&2
  exit 1
}

# ------------------------------------------------------------------- pg_dump
# In-container Unix-socket trust (upstream compose: "trust for connections
# from inside this container only") — no password in argv or env (D-19b).
log "Dumping database (pg_dump -Fc) via the postgres container."
compose exec -T postgres pg_dump -U artex -Fc artex > "$STAGING/artex.dump" \
  || fail "pg_dump failed (is the stack running? check: docker compose ... ps)."
[ -s "$STAGING/artex.dump" ] || fail "pg_dump produced an empty dump."
chmod 600 "$STAGING/artex.dump"

# --------------------------------------------------------------------- tars
# data/ excluding the live pgdata (the dump is the database backup).
log "Archiving ${BASE}/data (excluding live pgdata) and ${BASE}/keys."
$SUDO tar -C "$BASE" --exclude='data/pgdata' -cf "$STAGING/artex.data.tar" data \
  || fail "tar of data/ failed."
$SUDO tar -C "$BASE/keys" -cf "$STAGING/artex.keys.tar" . \
  || fail "tar of keys/ failed (is keys/ populated? has the panel run yet?)."
$SUDO chown "$(id -un):$(id -gn)" "$STAGING"/*.tar 2>/dev/null || true
chmod 600 "$STAGING"/*.tar

# ------------------------------------------------------------------- upload
log "Logging in to Azure via the VM managed identity."
az login --identity --output none >/dev/null \
  || fail "'az login --identity' failed — check the MI and its 'ARTEX Storage Backup Writer' role (D-16)."

upload_and_verify() { # upload_and_verify <local-file> <blob-name>
  local file="$1" blob="$2" size remote
  log "Uploading $blob"
  az storage blob upload \
    --account-name "$STORAGE_ACCOUNT" --container-name "$BACKUP_CONTAINER" \
    --name "$blob" --file "$file" --auth-mode login --only-show-errors \
    || fail "az storage blob upload of $blob failed."
  log "Verifying $blob"
  remote="$(az storage blob show \
    --account-name "$STORAGE_ACCOUNT" --container-name "$BACKUP_CONTAINER" \
    --name "$blob" --auth-mode login \
    --query "properties.contentLength" -o tsv 2>/dev/null)" \
    || fail "Blob $blob not readable after upload (az storage blob show failed)."
  size="$(stat -c %s "$file")"
  [ "$remote" = "$size" ] \
    || fail "Size mismatch for $blob: uploaded $size bytes, remote reports ${remote:-<none>}."
}

# Must live under the storage lifecycle policy's prefixMatch (infra/main.bicep):
# blobs outside 'artex-db/' never expire, and expiry is the VM MI's ONLY
# delete path (its backup role has no delete permission — D-16). Changing this
# literal silently disables 14-day retention.
BLOB_PREFIX="artex-db/$RUN_TS"
upload_and_verify "$STAGING/artex.dump"     "${BLOB_PREFIX}/artex.dump"
upload_and_verify "$STAGING/artex.keys.tar" "${BLOB_PREFIX}/artex.keys.tar"
upload_and_verify "$STAGING/artex.data.tar" "${BLOB_PREFIX}/artex.data.tar"

# ------------------------------------------------------------------- cleanup
log "Backup verified; removing local staging."
rm -rf "$STAGING"
rm -f "$MARKER"
log "Backup complete: ${BLOB_PREFIX}/artex.{dump,keys.tar,data.tar} in ${BACKUP_CONTAINER} @ ${STORAGE_ACCOUNT}."