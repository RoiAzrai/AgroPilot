#!/usr/bin/env bash
# Runs on the server, from its own release directory (deploy-compose.sh puts it there).
#
#   server.sh <release name>
#
# Exit codes:
#   0  deployed, all services healthy
#   1  failed and rolled back to the last good release, or failed before the running
#      services were touched
#   2  manual action needed: no release to roll back to, or the rollback failed
#   3  refused before changing anything
set -euo pipefail

STACK=${STACK_DIR:-$HOME/agropilot-stack}
PROJECT=${PROJECT:-agropilot}
WAIT_TIMEOUT=${WAIT_TIMEOUT:-300}
MIN_FREE_MB=${MIN_FREE_MB:-2000}
# A variable set in the shell would win over the .env of a release, also in a rollback.
unset IMAGE_TAG DOCKERHUB_USER POSTGRES_PASSWORD
INITIALIZED=$STACK/db-initialized
LAST_GOOD=$STACK/last-good-release

log() { printf '%s [deploy] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
refuse() { log "REFUSED: $* (nothing was changed)"; exit 3; }
sanitize() { sed -E 's#(://[^:/@[:space:]]+:)[^@[:space:]]+@#\1***@#g'; }

dk() {
  if docker info >/dev/null 2>&1; then docker "$@"; else sudo -n docker "$@"; fi
}

# dc <release name> <compose arguments...>
dc() {
  local dir=$STACK/releases/$1
  shift
  dk compose -p "$PROJECT" --project-directory "$dir" \
    -f "$dir/compose.yaml" "$@" </dev/null
}

sql() {   # sql <release> <statement>
  dc "$1" exec -T db psql -X -At -v ON_ERROR_STOP=1 -U agropilot -d registry -c "$2"
}

release_tag() { sed -n 's/^IMAGE_TAG=//p' "$STACK/releases/$1/.env"; }

# -------------------------------------------------------------------------- steps

install_docker() {
  if command -v docker >/dev/null 2>&1 && dk compose version >/dev/null 2>&1; then return 0; fi
  log "installing docker and the compose plugin"
  cloud-init status --wait >/dev/null 2>&1 || true
  local apt=(sudo -n env DEBIAN_FRONTEND=noninteractive apt-get
    -o DPkg::Lock::Timeout=600 -o Acquire::ForceIPv4=true)
  "${apt[@]}" update -q
  "${apt[@]}" install -y -q docker.io docker-compose-v2
  sudo -n systemctl enable --now docker.service
}

check_disk() {
  local free
  free=$(df -Pm "$STACK" | awk 'NR==2 {print $4}')
  (( free >= MIN_FREE_MB )) || { log "low disk space: $free MB free, need $MIN_FREE_MB MB"; return 1; }
}

prepare_database() {   # prepare_database <release>
  local tables
  dc "$1" up -d --wait --wait-timeout 180 db
  tables=$(sql "$1" "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'")
  # Over the network, with the password: a wrong secret fails here, before any service
  # is replaced. psql inside the db container would not ask for one.
  dc "$1" run --rm --no-deps -T registry python -c \
    'import os, sqlalchemy; sqlalchemy.create_engine(os.environ["DATABASE_URL"]).connect().close()' \
    || { log "cannot log in to the database with POSTGRES_PASSWORD"; return 1; }
  if [[ $tables == 0 ]]; then
    # An empty database on a server that had data is a problem to look at, not to fill.
    if [[ -e $INITIALIZED ]]; then
      log "the database has no tables on a server that had data; not seeding"
      return 1
    fi
    log "seeding the empty database"
    dc "$1" run --rm --no-deps -T registry python seed_db.py
  else
    log "database has data, not seeding"
  fi
  touch "$INITIALIZED"
}

start_services() {   # start_services <release>
  dc "$1" up -d --wait --wait-timeout "$WAIT_TIMEOUT" --remove-orphans
}

# /health does not touch the database or S3, so check both.
verify() {   # verify <release>
  local plot code
  code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' http://127.0.0.1:8000/v1/farms) || true
  [[ $code == 200 ]] || { log "GET /v1/farms answered $code"; return 1; }
  plot=$(sql "$1" "SELECT plot_id FROM plot_photos ORDER BY plot_id LIMIT 1")
  if [[ -z $plot ]]; then
    log "WARNING: no photo in the database, S3 was not checked"
    return 0
  fi
  code=$(curl -s -o /dev/null -m 45 -w '%{http_code}' "http://127.0.0.1:8000/v1/plots/$plot/photo") || true
  [[ $code == 200 ]] || { log "an existing photo answered $code (S3, IAM role or IMDS hop limit)"; return 1; }
  log "an existing photo loads from S3"
}

prune() {   # keeps the images and directories of this release and of the previous good one
  local current=$1 previous=$2 keep service tag name
  keep=" $(release_tag "$current") "
  [[ -z $previous ]] || keep+="$(release_tag "$previous") "
  local user
  user=$(sed -n 's/^DOCKERHUB_USER=//p' "$STACK/releases/$current/.env")
  for service in registry-service weather-service planner-service frontend; do
    for tag in $(dk images "$user/$service" --format '{{.Tag}}'); do
      [[ $tag == '<none>' || $keep == *" $tag "* ]] || dk rmi "$user/$service:$tag" >/dev/null || true
    done
  done
  for name in $(ls -1 "$STACK/releases" | sort -r | tail -n +6); do
    [[ $name == "$current" || $name == "$previous" ]] || rm -rf -- "${STACK:?}/releases/$name"
  done
}

# Each attempt runs in a subshell with "set -e": the first failure stops it.
attempt() {   # attempt <function> <release>: the result is in RC
  set +e
  ( set -e; "$1" "$2" )
  RC=$?
  set -e
}

prepare() {
  check_disk
  dc "$1" config --quiet
  # Tags are commit shas, so a local image with the tag is the right one.
  dc "$1" pull --quiet --policy missing
  prepare_database "$1"
}

switch() {
  start_services "$1"
  verify "$1"
}

diagnostics() {   # diagnostics <release>
  dc "$1" ps -a || true
  dc "$1" logs --no-color --tail 20 2>&1 | sanitize || true
}

main() {
  local release=${1:-} previous=""
  [[ $release =~ ^[A-Za-z0-9._-]+$ && -f $STACK/releases/$release/.env ]] \
    || refuse "usage: server.sh <release name>"
  exec 9>"$STACK/deploy.lock"
  flock -n 9 || refuse "another deploy is already running"

  install_docker
  if [[ -f $LAST_GOOD ]]; then previous=$(<"$LAST_GOOD"); fi
  log "deploying $release (last good: ${previous:-none})"

  attempt prepare "$release"
  if (( RC != 0 )); then
    log "FAILED before the services were replaced"
    exit 1
  fi

  attempt switch "$release"
  if (( RC == 0 )); then
    echo "$release" > "$LAST_GOOD"
    prune "$release" "$previous"
    dc "$release" ps
    log "SUCCESS: $release is live and healthy"
    return 0
  fi

  log "DEPLOY FAILED"
  diagnostics "$release"
  if [[ -z $previous || ! -f $STACK/releases/$previous/.env ]]; then
    log "NO ROLLBACK POSSIBLE: there is no earlier good release. Manual action needed."
    exit 2
  fi
  log "ROLLING BACK to $previous"
  attempt switch "$previous"
  if (( RC == 0 )); then
    log "ROLLED BACK: healthy on $previous. The deploy of $release FAILED."
    exit 1
  fi
  diagnostics "$previous"
  log "ROLLBACK FAILED: manual action needed."
  exit 2
}

main "$@"
