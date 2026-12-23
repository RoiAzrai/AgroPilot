#!/usr/bin/env bash
# Runs on the GitHub Actions runner (or on a laptop). Writes the env
# files from the environment, copies them with compose.yaml to the server and
# runs server.sh there. The server needs no git clone.
#
#   deploy/compose/deploy-compose.sh <host> <ssh key path>
#
# Environment:
#   required: IMAGE_TAG POSTGRES_PASSWORD AWS_S3_BUCKET AWS_REGION
#   optional: DOCKERHUB_USER (dockerazrai)
set -euo pipefail

fail() { echo "ERROR: $*" >&2; exit 1; }

[[ $# == 2 ]] || fail "usage: $0 <host> <ssh key path>"
HOST=$1
KEY=$2
DOCKERHUB_USER=${DOCKERHUB_USER:-dockerazrai}
[[ $DOCKERHUB_USER =~ ^[a-z0-9]+$ ]] || fail "DOCKERHUB_USER is not a Docker Hub user name"
[[ ${IMAGE_TAG:-} =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ && $IMAGE_TAG != latest ]] \
  || fail "IMAGE_TAG is empty, 'latest' or not an image tag"
[[ ${POSTGRES_PASSWORD:-} =~ ^[A-Za-z0-9._~-]+$ ]] \
  || fail "POSTGRES_PASSWORD is empty or not URL-safe (letters, digits, . _ ~ -)"
[[ ${AWS_S3_BUCKET:-} =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || fail "AWS_S3_BUCKET is not a bucket name"
[[ ${AWS_REGION:-} =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || fail "AWS_REGION is not a region name"
[[ -f $KEY ]] || fail "no SSH key at $KEY"

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)

# ------------------------------------------------------------------ the release files
umask 077
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT
mkdir -p "$BUILD"/services/{registry,weather,planner}-service
cp "$ROOT/compose.yaml" "$HERE/server.sh" "$BUILD/"

printf 'POSTGRES_PASSWORD=%s\nDOCKERHUB_USER=%s\nIMAGE_TAG=%s\n' \
  "$POSTGRES_PASSWORD" "$DOCKERHUB_USER" "$IMAGE_TAG" > "$BUILD/.env"

cat > "$BUILD/services/registry-service/.env" <<ENV
DB_CONNECT_TIMEOUT_SECONDS=3
DB_BUSY_TIMEOUT_SECONDS=5
DB_POOL_TIMEOUT_SECONDS=5
AWS_S3_BUCKET=$AWS_S3_BUCKET
AWS_REGION=$AWS_REGION
ENV

cat > "$BUILD/services/weather-service/.env" <<'ENV'
PROVIDER_BASE_URL=https://api.open-meteo.com/v1/forecast
PROVIDER_API_KEY=
PROVIDER_ATTEMPT_TIMEOUT_SECONDS=1.5
PROVIDER_RETRIES=2
PROVIDER_RETRY_BACKOFF_SECONDS=0.2
REFRESH_DEADLINE_SECONDS=5
FORECAST_FRESH_SECONDS=10800
FORECAST_MAX_STALE_SECONDS=86400
FAILURE_PAUSE_SECONDS=60
RETRY_AFTER_SECONDS=5
ENV

# REGISTRY_URL and WEATHER_URL come from compose.yaml.
cat > "$BUILD/services/planner-service/.env" <<'ENV'
REGISTRY_TIMEOUT_SECONDS=3
WEATHER_TIMEOUT_SECONDS=6
MAX_DAILY_RUN_MINUTES=1440
WEATHER_REFRESH_DEADLINE_SECONDS=5
RETRY_AFTER_SECONDS=5
UPSTREAM_MAX_CONNECTIONS=20
ENV

# ------------------------------------------------------------------ copy and run
SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15
  -o ServerAliveInterval=15 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "ubuntu@$HOST" "$@"; }

# One directory per run, so a rollback finds the previous compose files and env files.
RELEASE="$(date -u +%Y%m%dT%H%M%SZ)-${IMAGE_TAG:0:12}"
DEST="agropilot-stack/releases/$RELEASE"

echo "== copying release $RELEASE to $HOST"
remote "umask 077; mkdir -p '$DEST'"
# tar over ssh keeps the hidden files and the 600/700 modes; nothing is in any argv.
tar -C "$BUILD" -cf - . | remote "umask 077; tar -C '$DEST' -xf -"

# Detached: if the SSH session drops, the deploy still finishes on the server.
remote "cd '$DEST' && { nohup bash server.sh '$RELEASE' > deploy.log 2>&1 & pid=\$!; tail -n +1 -f --pid=\$pid deploy.log; wait \$pid; }"
