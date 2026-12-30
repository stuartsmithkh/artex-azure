#!/usr/bin/env bash
# ARTEX deploy / update (RUNBOOK sections 1.3, 2.2).
#
# The INSTALLED copy (/srv/artex/deploy.sh, installed by bootstrap.sh) is what
# `az vm run-command` and day-to-day updates execute — never a streamed repo
# copy (D-26c). bootstrap.sh refreshes this file on every run.
#
# Usage (on the VM, as root or via sudo):
#   sudo /srv/artex/deploy.sh [tag]
#     tag  — release tag with leading v (e.g. v0.7.3) or a full commit SHA
#            (D-22). Omit to redeploy the tag currently in .env.
#
# Idempotent. Refuses to run before bootstrap and refuses to deploy any tag
# with no entry in pins.txt (D-26a: pull by digest, re-tag locally).

set -euo pipefail

BASE="/srv/artex"
PINS_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pins.txt"
HEALTH_URL="http://127.0.0.1:8787/api/health"
READY_URL="http://127.0.0.1:8787/api/ready"
REPO_URL="https://github.com/BaaRai/ARTEX.git"

log() { echo "[deploy $(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# ------------------------------------------------------------ bootstrap gate
if [ ! -f "$BASE/.env" ] || [ ! -d "$BASE/app/.git" ]; then
  echo "ERROR: bootstrap has not run yet (missing ${BASE}/.env or ${BASE}/app)." >&2
  echo "       Bootstrap per RUNBOOK section 1.3 — stream the scripts tree and run:" >&2
  echo "         tar -C scripts -czf - . | ssh artex@<vm-ip> \"sudo mkdir -p ${BASE}/src \\" >&2
  echo "           && sudo tar -xzf - -C ${BASE}/src \\" >&2
  echo "           && sudo bash ${BASE}/src/bootstrap.sh -Suffix <suffix> -Tag <tag>\"" >&2
  exit 1
fi

# The .env is 0600 artex-owned; this script normally runs as root (run-command
# uses sudo). If not root, re-exec under sudo so .env reads and docker work.
if [ "$(id -u)" -ne 0 ]; then
  exec sudo /srv/artex/deploy.sh "$@"
fi

# ------------------------------------------------- IMDS isolation precondition
# D-17: the DOCKER-USER drops from cloud-init MUST be present before we start
# untrusted task containers. Fail loudly rather than run without isolation.
# The source-subnet rules are the load-bearing protection and are checked
# STRICTLY. The interface rules are defence in depth; the '-i br-*' wildcard is
# not guaranteed to be accepted by every iptables backend (see
# artex-imds-isolation.sh), so it is checked best-effort: present-or-warn,
# never blocking a deploy that has the subnet rules in place.
log "Verifying IMDS / host-agent isolation (DOCKER-USER drops, D-17)."
check_drop() { # check_drop <match-args...>
  iptables -C DOCKER-USER "$@" -j DROP 2>/dev/null \
    || die "Missing isolation rule: iptables -C DOCKER-USER $* -j DROP. Re-run cloud-init's /usr/local/sbin/artex-imds-isolation.sh (systemctl restart artex-imds-isolation) before deploying."
}
check_drop_optional() { # check_drop_optional <match-args...> — warn, never block
  iptables -C DOCKER-USER "$@" -j DROP 2>/dev/null \
    || log "WARNING: interface-scoped drop absent (iptables -C DOCKER-USER $* -j DROP). Subnet-scoped rules cover the same traffic; see artex-imds-isolation.sh."
}
for iface in docker0 'br-*'; do
  if [ "$iface" = 'docker0' ]; then
    check_drop -i "$iface" -d 169.254.169.254
    check_drop -i "$iface" -d 168.63.129.16
  else
    check_drop_optional -i "$iface" -d 169.254.169.254
    check_drop_optional -i "$iface" -d 168.63.129.16
  fi
done
for subnet in \
  172.17.0.0/16 172.18.0.0/16 172.19.0.0/16 172.20.0.0/16 \
  172.21.0.0/16 172.22.0.0/16 172.23.0.0/16 172.24.0.0/16 \
  172.25.0.0/16 172.26.0.0/16 172.27.0.0/16 172.28.0.0/16 \
  172.29.0.0/16 172.30.0.0/16 172.31.0.0/16; do
  check_drop -s "$subnet" -d 169.254.169.254
  check_drop -s "$subnet" -d 168.63.129.16
done
log "Isolation rules present."

# ------------------------------------------------------------- target version
CURRENT_TAG="$(sed -n 's/^ARTEX_IMAGE_TAG=//p' "$BASE/.env" | tail -n1)"
TARGET_ARG="${1:-}"
if [ -n "$TARGET_ARG" ]; then
  if [[ "$TARGET_ARG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    TARGET_TAG="$TARGET_ARG"
    COMMIT_REF="$TARGET_TAG"
  elif [[ "$TARGET_ARG" =~ ^[0-9a-f]{7,40}$ ]]; then
    # Commit SHA: hard-pin the source (D-22); images stay on the pinned tag.
    COMMIT_REF="$TARGET_ARG"
    TARGET_TAG="${CURRENT_TAG:-}"
    [ -n "$TARGET_TAG" ] || die "Commit SHA given but .env has no ARTEX_IMAGE_TAG to pair with."
    log "Deploying commit ${TARGET_ARG} with pinned image tag ${TARGET_TAG}."
  else
    die "Argument must be a v-prefixed tag (e.g. v0.7.3) or a commit SHA (D-22), got '$TARGET_ARG'."
  fi
else
  TARGET_TAG="${CURRENT_TAG:-}"
  [ -n "$TARGET_TAG" ] || die "No tag argument and .env has no ARTEX_IMAGE_TAG."
  COMMIT_REF="$TARGET_TAG"
fi

# --------------------------------------------------------------- pins.txt gate
[ -f "$PINS_FILE" ] || die "Pins file not found next to deploy.sh: ${PINS_FILE}. Re-run bootstrap.sh to install it (D-26c)."

pin_for() { # pin_for <image:tag> -> digest or empty
  awk -v ref="$1" '$1 == ref { print $2 }' "$PINS_FILE"
}

sha_for() { # sha_for <image:tag> -> optional expected source commit SHA (3rd column), or empty
  awk -v ref="$1" '$1 == ref { print $3 }' "$PINS_FILE"
}

for image in artex artex-runner artex-worker artex-egress-proxy; do
  ref="ghcr.io/baarai/${image}:${TARGET_TAG}"
  digest="$(pin_for "$ref")"
  [ -n "$digest" ] || die "REFUSING: no pin entry for ${ref} in ${PINS_FILE} (D-26a).
       Bump procedure: resolve the digest with
         docker buildx imagetools inspect ${ref}
       add '<image:tag> <sha256:...>' to pins.txt, commit, and re-deploy."
  log "Pinned: ${ref} -> ${digest}"
done

# ------------------------------------------------------------------ source sync
log "Syncing ARTEX source in ${BASE}/app."
git -C "$BASE/app" remote set-url origin "$REPO_URL"
if ! git -C "$BASE/app" fetch --tags origin 2>/dev/null; then
  # Shallow clones cannot always fetch arbitrary refs; fetch the exact ref.
  # Tags need the explicit refs/tags refspec (a bare tag name is not a valid
  # refspec); a commit SHA can be fetched directly.
  if [[ "$COMMIT_REF" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    git -C "$BASE/app" fetch --depth 1 origin \
      "refs/tags/${COMMIT_REF}:refs/tags/${COMMIT_REF}" \
      || die "git fetch of tag '${COMMIT_REF}' failed."
  else
    git -C "$BASE/app" fetch --depth 1 origin "$COMMIT_REF" \
      || die "git fetch of '${COMMIT_REF}' failed."
  fi
fi
git -C "$BASE/app" checkout --force "$COMMIT_REF" \
  || die "git checkout of '${COMMIT_REF}' failed."
# Optional source pin (third column of pins.txt): images are digest-pinned, but a
# git tag is mutable — if pins.txt records the commit SHA the tag pointed at when
# the digests were resolved, verify the checkout matches so a moved/force-pushed
# upstream tag cannot silently change the deployed source. Absent column = no check.
EXPECTED_SHA="$(sha_for "ghcr.io/baarai/artex:${TARGET_TAG}")"
if [ -n "$EXPECTED_SHA" ]; then
  ACTUAL_SHA="$(git -C "$BASE/app" rev-parse HEAD)"
  if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    die "Source pin mismatch: pins.txt expects ${TARGET_TAG} @ ${EXPECTED_SHA}, checkout gave ${ACTUAL_SHA}. The upstream tag appears to have moved — re-verify the release and update pins.txt (D-26a)."
  fi
  log "Source pin verified: ${TARGET_TAG} @ ${EXPECTED_SHA}"
fi
git -C "$BASE/app" log -1 --oneline
chown -R artex:artex "$BASE/app"

# -------------------------------------------------- pull by digest, re-tag (D-26a)
for image in artex artex-runner artex-worker artex-egress-proxy; do
  ref="ghcr.io/baarai/${image}:${TARGET_TAG}"
  digest="$(pin_for "$ref")"
  log "Pulling ${ref} by digest."
  docker pull "${ref}@${digest}" || die "docker pull of ${ref}@${digest} failed."
  # Re-tag locally so compose resolves the image without contacting the registry.
  docker tag "${ref}@${digest}" "$ref" || die "docker tag failed for ${ref}."
done

# ------------------------------------------------------------------- .env tag
if [ "$CURRENT_TAG" != "$TARGET_TAG" ]; then
  log "Updating ARTEX_IMAGE_TAG in ${BASE}/.env: ${CURRENT_TAG:-<unset>} -> ${TARGET_TAG}"
  if grep -q '^ARTEX_IMAGE_TAG=' "$BASE/.env"; then
    sed -i "s|^ARTEX_IMAGE_TAG=.*|ARTEX_IMAGE_TAG=${TARGET_TAG}|" "$BASE/.env"
  else
    echo "ARTEX_IMAGE_TAG=${TARGET_TAG}" >> "$BASE/.env"
  fi
fi

# ------------------------------------------------------------------ start stack
# Validated invocation: ghcr compose file ONLY (upstream docker-compose.yml is
# the alternative source-build file, not a base overlay) + our override.
compose() {
  docker compose --project-directory "$BASE" --env-file "$BASE/.env" \
    --file "$BASE/app/docker-compose.ghcr.yml" \
    --file "$BASE/overrides/pgdata-path.yml" "$@"
}

log "Starting the stack (docker compose up -d)."
compose up -d || die "docker compose up -d failed."

# ----------------------------------------------------------------- health-check
log "Waiting for the ARTEX panel health endpoint: ${HEALTH_URL}"
ok=0
for i in $(seq 1 60); do
  if curl -fsS --max-time 5 "$HEALTH_URL" >/dev/null 2>&1; then ok=1; break; fi
  sleep 5
done
if [ "$ok" -ne 1 ]; then
  echo "ERROR: panel health check (${HEALTH_URL}) did not pass after 5 minutes." >&2
  echo "       Inspect with: docker compose --project-directory ${BASE} --env-file ${BASE}/.env \\" >&2
  echo "         --file ${BASE}/app/docker-compose.ghcr.yml --file ${BASE}/overrides/pgdata-path.yml ps" >&2
  exit 1
fi
log "Panel is healthy. Readiness: ${READY_URL}"
curl -fsS --max-time 10 "$READY_URL" >/dev/null \
  || log "WARNING: /api/ready not green yet — it may still be initialising."

log "Deploy complete: ${COMMIT_REF} (images ${TARGET_TAG})."