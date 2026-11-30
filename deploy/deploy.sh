#!/usr/bin/env bash
# AgroPilot production deploy. Runs ON the EC2 server as user "ubuntu".
#
#   deploy.sh <40-char commit sha>   bring the server up on that commit (rolls back on failure)
#   deploy.sh --preflight            only check the server, change nothing
#   deploy.sh --start-db             migration runbook only (deploy/README.md): start the
#                                    PostgreSQL container with the credentials already in
#                                    the registry's .env
#
# A deploy reads these from the environment (the workflow sets them; never printed):
#   POSTGRES_PASSWORD, AWS_S3_BUCKET, AWS_REGION
# The branch a commit must be on is "main", unless $STATE/allowed-branch says otherwise
# (only the rehearsal workflow writes that file; the production workflow deletes it).
#
# Exit codes:
#   0  deployed, all services healthy
#   1  deploy failed, rolled back, server healthy on the last known good commit
#   2  manual action needed: the rollback failed, or provision failed and restoring
#      the files it wrote failed too
#   3  refused before changing anything (bad input, another deploy running, preflight,
#      commit not on the allowed branch, database state)
#   4  provision failed: every file it wrote was restored from its backup and the app
#      services were not restarted (installed packages, swap and docker stay)
set -euo pipefail

APP=/home/ubuntu/AgroPilot
SVC=$APP/services
UV=/home/ubuntu/.local/bin/uv
UV_VERSION=0.13.9
# Every uv call (sync, run), also during a rollback, uses Python 3.12. The units run
# .venv/bin/uvicorn directly, so they get whatever "uv sync" built.
export UV_PYTHON=3.12
STATE=/home/ubuntu/.agropilot-deploy
PREV=$STATE/prev
JOURNAL=$STATE/provision-journal
LAST_GOOD=$STATE/last-good-sha
HISTORY=$STATE/history.log
LOCK=$STATE/deploy.lock
ALLOWED_BRANCH_FILE=$STATE/allowed-branch
MARKER=$STATE/db-initialized
PENDING=$STATE/db-bootstrap-pending
PG_ENV_FILE=$STATE/postgres.env
UNIT_DIR=/etc/systemd/system
UNITS=(registry weather planner frontend)   # restart order
PY_SERVICES=(registry-service weather-service planner-service)
APT_PACKAGES=(git curl ca-certificates docker.io nodejs npm)
REQUIRED_OS="Ubuntu 26.04"
DISK_MB=1500
SWAP_FILE=/swapfile
SWAP_MB=2048
PG_IMAGE=postgres:18
PG_CONTAINER=agropilot-postgres
PG_VOLUME=agropilot-pgdata
PG_MOUNT=/var/lib/postgresql   # the VOLUME that postgres:18 declares
PG_USER=agropilot
PG_DB=registry
PG_HOST=127.0.0.1
PG_PORT=5432
PG_INITDB_ARGS="--encoding=UTF8 --locale=C.UTF-8 --locale-provider=libc"
PG_LOCALE_EXPECTED="UTF8 c C.UTF-8 C.UTF-8"   # encoding, provider, collate, ctype

SHA=""
BRANCH=main
ATTEMPT_RC=0
DB_ACTION=""   # "use" (marker present) or "seed" (clean machine), set by plan_db
URL_USER="" URL_PASSWORD="" URL_HOST="" URL_PORT="" URL_DB=""

log() { printf '%s [deploy] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
refuse() { log "REFUSED: $* (nothing was changed)"; exit 3; }
record() { printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$1" "$2" >> "$HISTORY"; }
sanitize() { sed -E 's#(://[^:/@[:space:]]+:)[^@[:space:]]+@#\1***@#g'; }
dk() { sudo -n docker "$@"; }

retry() {   # retry <attempts> <command...>
  local n=$1 i
  shift
  for ((i = 1; i <= n; i++)); do
    if "$@"; then return 0; fi
    log "attempt $i/$n failed: $*"
    sleep $((i * 3))
  done
  return 1
}

# ---------------------------------------------------------------- URL helpers

url_encode() {   # percent-encode everything but RFC 3986 unreserved characters
  local LC_ALL=C s=$1 out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case $c in
      [A-Za-z0-9._~-]) out+=$c ;;
      *) printf -v c '%%%02X' "'$c"; out+=$c ;;
    esac
  done
  printf '%s' "$out"
}

url_decode() {
  local LC_ALL=C s=$1 out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    if [[ $c == % && ${s:i+1:2} =~ ^[0-9A-Fa-f]{2}$ ]]; then
      printf -v c "\\x${s:i+1:2}"
      i=$((i + 2))
    fi
    out+=$c
  done
  printf '%s' "$out"
}

parse_db_url() {   # sets URL_USER URL_PASSWORD (decoded) URL_HOST URL_PORT URL_DB
  local re='^postgresql(\+[a-z0-9]+)?://([^:@/]+):([^@/]*)@([^:/]+):([0-9]+)/([^?/]+)$'
  [[ $1 =~ $re ]] || return 1
  URL_USER=${BASH_REMATCH[2]}
  URL_PASSWORD=$(url_decode "${BASH_REMATCH[3]}")
  URL_HOST=${BASH_REMATCH[4]}
  URL_PORT=${BASH_REMATCH[5]}
  URL_DB=${BASH_REMATCH[6]}
}

env_value() {   # env_value <file> <KEY>: the last value of KEY, empty if absent
  sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1
}

database_url() {
  printf 'postgresql+psycopg://%s:%s@%s:%s/%s' \
    "$PG_USER" "$(url_encode "$POSTGRES_PASSWORD")" "$PG_HOST" "$PG_PORT" "$PG_DB"
}

# ------------------------------------------- generated files (heredocs, no secrets logged)
# Keys and values match each service's .env.example; DATABASE_URL, AWS_S3_BUCKET and
# AWS_REGION come from the workflow. No key may be added here that an older commit does
# not know: the Python services refuse unknown keys, and a rollback runs older code
# with these files.

gen_registry_env() {
  cat <<EOF
# Written by deploy/deploy.sh on every deploy. Changes made by hand are overwritten.
DATABASE_URL=$(database_url)
DB_CONNECT_TIMEOUT_SECONDS=3
DB_BUSY_TIMEOUT_SECONDS=5
DB_POOL_TIMEOUT_SECONDS=5
AWS_S3_BUCKET=$AWS_S3_BUCKET
AWS_REGION=$AWS_REGION
EOF
}

gen_weather_env() {
  cat <<'EOF'
# Written by deploy/deploy.sh on every deploy. Changes made by hand are overwritten.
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
EOF
}

gen_planner_env() {
  cat <<'EOF'
# Written by deploy/deploy.sh on every deploy. Changes made by hand are overwritten.
REGISTRY_URL=http://127.0.0.1:8000
WEATHER_URL=http://127.0.0.1:8001
REGISTRY_TIMEOUT_SECONDS=3
WEATHER_TIMEOUT_SECONDS=6
MAX_DAILY_RUN_MINUTES=1440
WEATHER_REFRESH_DEADLINE_SECONDS=5
RETRY_AFTER_SECONDS=5
UPSTREAM_MAX_CONNECTIONS=20
EOF
}

gen_frontend_env() {
  cat <<'EOF'
# Written by deploy/deploy.sh on every deploy. Changes made by hand are overwritten.
REGISTRY_URL=http://127.0.0.1:8000
WEATHER_URL=http://127.0.0.1:8001
PLANNER_URL=http://127.0.0.1:8002
REGISTRY_TIMEOUT_MS=5000
PLANNER_TIMEOUT_MS=12000
HEALTH_TIMEOUT_MS=2000
PHOTO_TIMEOUT_MS=45000
EOF
}

# Read by "docker run --env-file" (values are taken literally). Only used when the
# container initializes an empty volume; later the database keeps its own password.
gen_postgres_env() {
  cat <<EOF
POSTGRES_USER=$PG_USER
POSTGRES_PASSWORD=$POSTGRES_PASSWORD
POSTGRES_DB=$PG_DB
POSTGRES_INITDB_ARGS=$PG_INITDB_ARGS
EOF
}

gen_python_unit() {   # gen_python_unit <name> <port> <after>
  cat <<EOF
# Written by deploy/deploy.sh on every deploy. Changes made by hand are overwritten.
[Unit]
Description=AgroPilot $1-service
After=$3

[Service]
User=ubuntu
WorkingDirectory=$SVC/$1-service
ExecStart=$SVC/$1-service/.venv/bin/uvicorn main:app --host 127.0.0.1 --port $2
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
}

gen_registry_unit() { gen_python_unit registry 8000 "network.target docker.service"; }
gen_weather_unit() { gen_python_unit weather 8001 "network.target"; }
gen_planner_unit() { gen_python_unit planner 8002 "network.target registry.service weather.service"; }

gen_frontend_unit() {
  cat <<EOF
# Written by deploy/deploy.sh on every deploy. Changes made by hand are overwritten.
[Unit]
Description=AgroPilot frontend
After=network.target registry.service weather.service planner.service

[Service]
User=ubuntu
WorkingDirectory=$SVC/frontend
Environment=NODE_ENV=production
Environment=NEXT_TELEMETRY_DISABLED=1
ExecStart=$SVC/frontend/node_modules/.bin/next start -p 3000
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
}

# -------------------------------------------- writing files with a backup and a journal

is_root_path() { [[ $1 == "$UNIT_DIR"/* ]]; }

put_file() {   # put_file <source> <dest> <mode>: atomic replace (rename in the same dir)
  local src=$1 dest=$2 mode=$3 tmp="$2.agropilot-new"
  if is_root_path "$dest"; then
    sudo -n install -m "$mode" -o root -g root "$src" "$tmp" \
      && { sudo -n mv -f "$tmp" "$dest" || { sudo -n rm -f "$tmp"; return 1; }; }
  else
    install -m "$mode" "$src" "$tmp" \
      && { mv -f "$tmp" "$dest" || { rm -f "$tmp"; return 1; }; }
  fi
}

remove_file() {
  if is_root_path "$1"; then sudo -n rm -f "$1"; else rm -f "$1"; fi
}

# write_file <generator> <dest> <mode>
# Writes only when the content changed. Before replacing, the current file is copied
# to $PREV; after a successful write, "<mode>|<dest>|<backup or ->" goes to the journal.
write_file() {
  local gen=$1 dest=$2 mode=$3 tmp backup=-
  tmp=$(mktemp "$STATE/new.XXXXXX")
  "$gen" > "$tmp"
  if [[ -f $dest ]] && cmp -s "$tmp" "$dest"; then
    rm -f "$tmp"
    return 0
  fi
  if [[ -f $dest ]]; then
    backup=$PREV/${dest//\//_}.prev
    cp -p "$dest" "$backup"
  fi
  if ! put_file "$tmp" "$dest" "$mode"; then
    rm -f "$tmp"
    log "could not write $dest"
    return 1
  fi
  rm -f "$tmp"
  printf '%s|%s|%s\n' "$mode" "$dest" "$backup" >> "$JOURNAL"
  log "wrote $dest"
}

# Undo every write in the journal, newest first. Returns 1 if any undo failed.
restore_written() {
  local lines=() i mode dest backup failed=0 units=0
  [[ -s $JOURNAL ]] || return 0
  mapfile -t lines < "$JOURNAL"
  for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
    IFS='|' read -r mode dest backup <<< "${lines[i]}"
    if is_root_path "$dest"; then units=1; fi
    if [[ $backup == - ]]; then
      if remove_file "$dest"; then log "restored: removed $dest (it did not exist before)"
      else log "RESTORE FAILED: could not remove $dest"; failed=1; fi
    elif put_file "$backup" "$dest" "$mode"; then
      log "restored $dest from $backup"
    else
      log "RESTORE FAILED: $dest (its backup is $backup)"
      failed=1
    fi
  done
  if (( units )); then sudo -n systemctl daemon-reload || failed=1; fi
  return "$failed"
}

# ------------------------------------------------------------- checks (change nothing)

os_name() { (. /etc/os-release 2>/dev/null && printf '%s %s' "${NAME:-}" "${VERSION_ID:-}"); }
swap_active() { [[ -n $(swapon --noheadings --show 2>/dev/null) ]]; }

preflight() {   # preflight deploy|check
  local problems=() cmd avail need os p
  os=$(os_name)
  [[ $os == "$REQUIRED_OS" ]] || problems+=("this script supports $REQUIRED_OS only, found: ${os:-unknown}")
  for cmd in git flock sudo ss; do
    command -v "$cmd" >/dev/null 2>&1 || problems+=("missing command: $cmd")
  done
  sudo -n true 2>/dev/null || problems+=("sudo needs a password")
  [[ -d $APP/.git ]] || problems+=("no git repository at $APP")
  need=$DISK_MB
  if ! swap_active; then need=$((need + SWAP_MB)); fi
  avail=$(df -Pm "$APP" 2>/dev/null | awk 'NR==2 {print $4}' || true)
  if [[ -z $avail ]] || (( avail < need )); then
    problems+=("low disk space: ${avail:-unknown} MB free, need $need MB")
  fi
  if [[ $1 == deploy ]]; then
    [[ -n ${POSTGRES_PASSWORD:-} ]] || problems+=("POSTGRES_PASSWORD is empty")
    [[ ${POSTGRES_PASSWORD:-} != *$'\n'* ]] || problems+=("POSTGRES_PASSWORD contains a newline")
    [[ ${AWS_S3_BUCKET:-} =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] \
      || problems+=("AWS_S3_BUCKET is empty or not a bucket name")
    [[ ${AWS_REGION:-} =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] \
      || problems+=("AWS_REGION is empty or not a region name")
  fi
  if (( ${#problems[@]} > 0 )); then
    for p in "${problems[@]}"; do log "preflight problem: $p"; done
    refuse "preflight failed"
  fi
  log "preflight OK"
}

read_branch() {
  BRANCH=main
  if [[ -f $ALLOWED_BRANCH_FILE ]]; then BRANCH=$(<"$ALLOWED_BRANCH_FILE"); fi
  [[ $BRANCH =~ ^[A-Za-z0-9._/-]+$ ]] || refuse "invalid branch in $ALLOWED_BRANCH_FILE"
  if [[ $BRANCH != main ]]; then log "allowed branch: $BRANCH (from $ALLOWED_BRANCH_FILE)"; fi
}

fetch_and_check() {
  retry 3 git -C "$APP" fetch --prune origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH" \
    || refuse "git fetch failed"
  git -C "$APP" cat-file -e "$SHA^{commit}" 2>/dev/null || refuse "commit $SHA not found"
  git -C "$APP" merge-base --is-ancestor "$SHA" "origin/$BRANCH" \
    || refuse "commit $SHA is not on origin/$BRANCH"
  if [[ -n $(git -C "$APP" status --porcelain --untracked-files=no) ]]; then
    log "WARNING: tracked files were changed by hand on the server; they will be overwritten:"
    git -C "$APP" status --short --untracked-files=no
  fi
}

# The database password is fixed when the volume is initialized. A secret that differs
# from the one in an existing .env would write a DATABASE_URL that cannot log in.
check_db_password() {
  local f=$SVC/registry-service/.env url
  [[ -f $f ]] || return 0
  url=$(env_value "$f" DATABASE_URL)
  [[ $url == postgresql* ]] || return 0
  parse_db_url "$url" || refuse "cannot read DATABASE_URL in $f"
  [[ $URL_PASSWORD == "$POSTGRES_PASSWORD" ]] \
    || refuse "POSTGRES_PASSWORD does not match the password in $f"
}

docker_installed() { command -v docker >/dev/null 2>&1; }
docker_ok() { docker_installed && dk info >/dev/null 2>&1; }
volume_exists() { docker_ok && dk volume inspect "$PG_VOLUME" >/dev/null 2>&1; }
container_exists() { docker_ok && dk container inspect "$PG_CONTAINER" >/dev/null 2>&1; }
container_running() {
  docker_ok && [[ $(dk container inspect -f '{{.State.Running}}' "$PG_CONTAINER" 2>/dev/null) == true ]]
}
port_in_use() { [[ -n $(ss -Hltn "sport = :$PG_PORT" 2>/dev/null) ]]; }
native_active() {
  [[ -n $(systemctl list-units --type=service --state=active --no-legend --plain 'postgresql*' 2>/dev/null) ]]
}
native_installed() {   # prints what was found, empty when nothing
  local found=()
  if [[ -n $(systemctl list-unit-files --no-legend 'postgresql*' 2>/dev/null) ]]; then
    found+=("postgresql systemd units")
  fi
  if [[ -e /etc/postgresql ]]; then found+=("/etc/postgresql"); fi
  if compgen -G '/var/lib/postgresql/*/main' >/dev/null; then found+=("/var/lib/postgresql/*/main"); fi
  printf '%s' "${found[*]}"
}

# The database state table (deploy/README.md). Evaluated in this order, before any change.
plan_db() {
  local found
  # A daemon that does not answer would look like "no volume, no container" below.
  if docker_installed && ! docker_ok; then
    refuse "docker is installed but the daemon does not answer; check with 'sudo systemctl status docker' and 'sudo docker info', start it with 'sudo systemctl start docker', then re-run"
  fi
  if native_active || { port_in_use && ! container_running; }; then
    refuse "native postgresql is active or $PG_HOST:$PG_PORT is in use; run the migration runbook"
  fi
  if [[ -f $MARKER ]]; then
    volume_exists || refuse "db-initialized marker exists but volume $PG_VOLUME is missing"
    DB_ACTION=use
    log "db: marker present, using volume $PG_VOLUME"
    return 0
  fi
  found=$(native_installed)
  if [[ -n $found ]]; then
    refuse "no db-initialized marker and native PostgreSQL is installed ($found); will not create or seed a database"
  fi
  if volume_exists && [[ ! -f $PENDING ]]; then
    refuse "volume $PG_VOLUME exists but was not created by this pipeline (no marker, no db-bootstrap-pending)"
  fi
  DB_ACTION=seed
  log "db: clean machine, the database will be created and seeded"
}

# ----------------------------------------------------------------------- provision

ensure_packages() {
  local missing=() p
  for p in "${APT_PACKAGES[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
  done
  if (( ${#missing[@]} == 0 )); then
    log "packages: all present"
    return 0
  fi
  log "packages: installing ${missing[*]}"
  if command -v cloud-init >/dev/null 2>&1; then cloud-init status --wait >/dev/null 2>&1 || true; fi
  retry 3 sudo -n apt-get -o DPkg::Lock::Timeout=600 update -q
  retry 3 sudo -n env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 \
    install -y -q --no-install-recommends "${missing[@]}"
}

ensure_swap() {
  if swap_active; then
    log "swap: already active"
    return 0
  fi
  log "swap: creating $SWAP_MB MB at $SWAP_FILE"
  if [[ ! -f $SWAP_FILE ]]; then
    sudo -n fallocate -l "${SWAP_MB}M" "$SWAP_FILE"
    sudo -n chmod 600 "$SWAP_FILE"
    sudo -n mkswap "$SWAP_FILE" >/dev/null
  fi
  sudo -n swapon "$SWAP_FILE"
  if ! grep -qE "^$SWAP_FILE[[:space:]]" /etc/fstab; then
    echo "$SWAP_FILE none swap sw 0 0" | sudo -n tee -a /etc/fstab >/dev/null
  fi
}

uv_version() { "$UV" --version 2>/dev/null | awk '{print $2}'; }

ensure_uv() {
  local have=""
  if [[ -x $UV ]]; then have=$(uv_version); fi
  if [[ $have == "$UV_VERSION" ]]; then
    log "uv: $UV_VERSION present"
    return 0
  fi
  log "uv: installing $UV_VERSION (found: ${have:-none})"
  curl -LsSf --retry 3 "https://astral.sh/uv/$UV_VERSION/install.sh" | env UV_NO_MODIFY_PATH=1 sh
  [[ $(uv_version) == "$UV_VERSION" ]]
}

# Download Python 3.12 here, before any file is written, so a failure ends in exit 4
# and not after "git reset". --no-bin: uv sync finds it without a link in ~/.local/bin.
ensure_python() {
  log "python: making sure uv has Python $UV_PYTHON"
  retry 3 "$UV" python install --no-bin "$UV_PYTHON"
}

ensure_docker() {
  sudo -n systemctl enable --now docker.service
  retry 5 dk info >/dev/null
}

# Write order (deploy/README.md): the four .env files, postgres.env, then the four units.
write_config() {
  write_file gen_registry_env "$SVC/registry-service/.env" 600
  write_file gen_weather_env "$SVC/weather-service/.env" 600
  write_file gen_planner_env "$SVC/planner-service/.env" 600
  write_file gen_frontend_env "$SVC/frontend/.env.local" 600
  write_file gen_postgres_env "$PG_ENV_FILE" 600
  write_file gen_registry_unit "$UNIT_DIR/registry.service" 644
  write_file gen_weather_unit "$UNIT_DIR/weather.service" 644
  write_file gen_planner_unit "$UNIT_DIR/planner.service" 644
  write_file gen_frontend_unit "$UNIT_DIR/frontend.service" 644
  if grep -q "|$UNIT_DIR/" "$JOURNAL" 2>/dev/null; then sudo -n systemctl daemon-reload; fi
  sudo -n systemctl enable --quiet "${UNITS[@]/%/.service}"
}

pg_sql() {   # one SQL statement through the container's local socket; prints the result
  dk exec "$PG_CONTAINER" psql -X -At -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" -c "$1"
}

public_table_count() { pg_sql "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'"; }

ensure_pg_image() {
  local volumes
  if ! dk image inspect "$PG_IMAGE" >/dev/null 2>&1; then retry 3 dk pull -q "$PG_IMAGE" >/dev/null; fi
  volumes=$(dk image inspect -f '{{json .Config.Volumes}}' "$PG_IMAGE")
  if [[ $volumes != "{\"$PG_MOUNT\":{}}" ]]; then
    log "db: $PG_IMAGE declares volumes $volumes, expected only $PG_MOUNT"
    return 1
  fi
}

run_pg_container() {
  dk run -d --name "$PG_CONTAINER" --restart unless-stopped \
    --env-file "$PG_ENV_FILE" \
    -p "$PG_HOST:$PG_PORT:5432" \
    --mount "type=volume,src=$PG_VOLUME,dst=$PG_MOUNT" \
    "$PG_IMAGE" >/dev/null
  log "db: started container $PG_CONTAINER ($PG_IMAGE)"
}

check_pg_mount() {   # exactly one mount: the named volume. Anything else loses data on re-create.
  local got want="1 volume $PG_VOLUME $PG_MOUNT"
  got=$(dk container inspect -f '{{len .Mounts}}{{range .Mounts}} {{.Type}} {{.Name}} {{.Destination}}{{end}}' "$PG_CONTAINER")
  if [[ $got != "$want" ]]; then
    log "db: unexpected mounts on $PG_CONTAINER: '$got', expected '$want'"
    return 1
  fi
}

wait_pg_ready() {   # over TCP: the entrypoint's temporary init server listens on the socket only
  local i
  for ((i = 1; i <= 60; i++)); do
    if dk exec "$PG_CONTAINER" pg_isready -q -h 127.0.0.1 -p 5432 -U "$PG_USER" -d "$PG_DB"; then
      log "db: ready"
      return 0
    fi
    sleep 2
  done
  log "db: not ready after 120 seconds"
  dk logs --tail 20 "$PG_CONTAINER" 2>&1 | sanitize || true
  return 1
}

check_pg_locale() {
  local got
  got=$(pg_sql "SELECT pg_encoding_to_char(encoding) || ' ' || datlocprovider::text || ' ' || datcollate || ' ' || datctype FROM pg_database WHERE datname = current_database()")
  if [[ $got != "$PG_LOCALE_EXPECTED" ]]; then
    log "db: database $PG_DB is '$got', expected '$PG_LOCALE_EXPECTED'"
    return 1
  fi
}

ensure_db_container() {
  local n
  ensure_pg_image
  if ! volume_exists; then
    [[ $DB_ACTION == seed ]] || { log "db: volume $PG_VOLUME is missing"; return 1; }
    touch "$PENDING"
    dk volume create "$PG_VOLUME" >/dev/null
    log "db: created volume $PG_VOLUME"
  fi
  if ! container_exists; then
    run_pg_container
  elif ! container_running; then
    dk start "$PG_CONTAINER" >/dev/null
    log "db: started the existing container $PG_CONTAINER"
  fi
  check_pg_mount
  wait_pg_ready
  check_pg_locale
  if [[ $DB_ACTION == use ]]; then
    n=$(pg_sql "SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tablename IN ('crops', 'soils', 'emitters', 'farms', 'plots')")
    if [[ $n != 5 ]]; then
      log "db: marker present but only $n of the 5 registry tables exist; not continuing"
      return 1
    fi
  else
    n=$(public_table_count)
    if [[ $n != 0 && ! -f $MARKER ]]; then
      log "db: no marker but the database has $n tables; check it by hand (if a seed finished, create $MARKER)"
      return 1
    fi
  fi
}

provision() {
  log "provision: start"
  ensure_packages
  ensure_swap
  ensure_uv
  ensure_python
  ensure_docker
  write_config
  ensure_db_container
  log "provision: done"
}

run_provision() {
  local rc
  : > "$JOURNAL"
  set +e
  ( set -e; provision )
  rc=$?
  set -e
  if (( rc == 0 )); then return 0; fi
  log "PROVISION FAILED (code $rc)"
  if restore_written; then
    record "$SHA" provision-failed-restored
    log "PROVISION FAILED: the files it wrote were restored from their backups; the app services were not restarted."
    exit 4
  fi
  record "$SHA" provision-failed-restore-failed
  log "PROVISION FAILED and restoring its files failed too: manual action needed (see $JOURNAL and $PREV)."
  exit 2
}

# ------------------------------------------------------------------ release steps

rollback_target() {   # rollback_target <currently-checked-out-sha>
  local prev=$1 good=""
  if [[ -f $LAST_GOOD ]]; then good=$(<"$LAST_GOOD"); fi
  if [[ $good =~ ^[0-9a-f]{40}$ ]] && git -C "$APP" cat-file -e "$good^{commit}" 2>/dev/null; then
    echo "$good"
  else
    echo "$prev"
  fi
}

sync_python() {
  local d v
  for d in "${PY_SERVICES[@]}"; do
    log "uv sync: $d (Python $UV_PYTHON)"
    (cd "$SVC/$d" && "$UV" sync --locked)
    v=$("$SVC/$d/.venv/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])')
    if [[ $v != "$UV_PYTHON" ]]; then
      log "$d: .venv has Python $v, expected $UV_PYTHON"
      return 1
    fi
  done
}

seed_if_needed() {
  local n
  if [[ $DB_ACTION != seed || -f $MARKER ]]; then return 0; fi
  n=$(public_table_count)
  if [[ $n != 0 ]]; then
    log "db: $n tables appeared before the seed; not seeding"
    return 1
  fi
  log "db: seeding"
  (cd "$SVC/registry-service" && .venv/bin/python seed_db.py)
  touch "$MARKER"
  rm -f "$PENDING"
  log "db: seeded, marker written"
}

build_frontend() {   # build_frontend <sha>: npm run build on every deploy
  local sha=$1 fe=$SVC/frontend lock_hash
  lock_hash=$(git -C "$APP" rev-parse "$sha:services/frontend/package-lock.json")
  cd "$fe"
  log "frontend: stopping the service for the build"
  sudo -n systemctl stop frontend.service
  if [[ -f node_modules/.agropilot-lock && $(<node_modules/.agropilot-lock) == "$lock_hash" ]]; then
    log "frontend: dependencies are up to date"
  else
    log "frontend: npm ci"
    npm ci --no-audit --no-fund
    echo "$lock_hash" > node_modules/.agropilot-lock
  fi
  log "frontend: npm run build"
  # Always from a clean .next: building on top of the old one reused stale cached
  # output and the server kept serving old CSS (observed 2026-11-25).
  rm -rf "$fe/.next"
  NEXT_TELEMETRY_DISABLED=1 npm run build
}

restart_all() {
  local u
  sudo -n systemctl reset-failed "${UNITS[@]/%/.service}" 2>/dev/null || true
  for u in "${UNITS[@]}"; do
    log "restarting $u"
    sudo -n systemctl restart "$u.service"
  done
}

http_code() { curl -s -o /dev/null -m 5 -w '%{http_code}' "$1" 2>/dev/null || true; }

wait_for_200() {   # wait_for_200 <name> <url>
  local name=$1 url=$2 i code=000
  for ((i = 1; i <= 30; i++)); do
    code=$(http_code "$url")
    if [[ $code == 200 ]]; then
      log "healthy: $name"
      return 0
    fi
    sleep 2
  done
  log "UNHEALTHY: $name ($url), last HTTP code: $code"
  return 1
}

verify_all() {
  wait_for_200 "registry" "http://127.0.0.1:8000/health"
  wait_for_200 "registry database (GET /v1/farms)" "http://127.0.0.1:8000/v1/farms"
  wait_for_200 "weather" "http://127.0.0.1:8001/health"
  wait_for_200 "planner" "http://127.0.0.1:8002/health"
  wait_for_200 "frontend" "http://127.0.0.1:3000/"
  log "soak test: 10 seconds, looking for crash loops"
  sleep 10
  local u state restarts
  for u in "${UNITS[@]}"; do
    state=$(systemctl is-active "$u.service" || true)
    restarts=$(systemctl show -p NRestarts --value "$u.service" 2>/dev/null || echo 0)
    if [[ $state != active || ${restarts:-0} != 0 ]]; then
      log "UNSTABLE: $u (state=$state, restarts=$restarts)"
      return 1
    fi
  done
  log "all services healthy and stable"
}

dump_diagnostics() {
  local u state
  for u in "${UNITS[@]}"; do
    state=$(systemctl is-active "$u.service" || true)
    log "---- $u (state: $state), last 15 log lines ----"
    sudo -n journalctl -u "$u.service" -n 15 --no-pager 2>&1 | sanitize || true
  done
}

deploy_release() {   # runs in a subshell with "set -e": the first failure stops it
  local sha=$1
  log "checking out $sha"
  git -C "$APP" reset --hard "$sha"
  sync_python
  seed_if_needed
  build_frontend "$sha"
  restart_all
  verify_all
}

attempt() {   # attempt <sha>: sets ATTEMPT_RC and never aborts the script
  set +e
  ( set -e; deploy_release "$1" )
  ATTEMPT_RC=$?
  set -e
}

# ---------------------------------------------------------------- --start-db

# Migration runbook step 7. Takes user, password and database from the registry's
# existing DATABASE_URL, so nobody types the password. Never deletes anything.
start_db() {
  local f=$SVC/registry-service/.env url
  mkdir -p "$STATE" "$PREV"
  chmod 700 "$STATE" "$PREV"
  exec 9>"$LOCK"
  flock -n 9 || refuse "a deploy is running"
  sudo -n true 2>/dev/null || refuse "sudo needs a password"
  docker_ok || refuse "docker is not installed or not running (runbook step 2)"
  if native_active; then refuse "native postgresql is still active (runbook step 6)"; fi
  if port_in_use; then refuse "$PG_HOST:$PG_PORT is in use"; fi
  if [[ -f $MARKER ]]; then refuse "$MARKER exists: this server is already migrated"; fi
  if volume_exists; then refuse "volume $PG_VOLUME already exists (see the runbook's cleanup)"; fi
  if container_exists; then refuse "container $PG_CONTAINER already exists (see the runbook's cleanup)"; fi
  url=$(env_value "$f" DATABASE_URL)
  parse_db_url "$url" || refuse "no PostgreSQL DATABASE_URL in $f"
  [[ $URL_USER == "$PG_USER" && $URL_DB == "$PG_DB" && $URL_PORT == "$PG_PORT" ]] \
    || refuse "DATABASE_URL in $f is not $PG_USER@...:$PG_PORT/$PG_DB"
  [[ $URL_HOST == 127.0.0.1 || $URL_HOST == localhost ]] || refuse "DATABASE_URL in $f does not point at this machine"
  [[ -n $URL_PASSWORD && $URL_PASSWORD != *$'\n'* ]] || refuse "the password in $f is empty or has a newline"
  POSTGRES_PASSWORD=$URL_PASSWORD
  write_file gen_postgres_env "$PG_ENV_FILE" 600
  ensure_pg_image
  dk volume create "$PG_VOLUME" >/dev/null
  log "db: created volume $PG_VOLUME"
  run_pg_container
  check_pg_mount
  wait_pg_ready
  check_pg_locale
  log "db: container ready: user=$PG_USER db=$PG_DB image=$PG_IMAGE volume=$PG_VOLUME at $PG_MOUNT"
  log "next: restore the dump (runbook step 8). This command does not write $MARKER."
}

# -------------------------------------------------------------------------- main

main() {
  case ${1:-} in
    --preflight)
      preflight check
      read_branch
      plan_db
      log "preflight only: nothing was changed"
      return 0
      ;;
    --start-db)
      start_db
      return 0
      ;;
  esac
  SHA=${1:-}
  [[ $SHA =~ ^[0-9a-f]{40}$ ]] || refuse "usage: deploy.sh <40-char commit sha> | --preflight | --start-db"
  mkdir -p "$STATE" "$PREV"
  chmod 700 "$STATE" "$PREV"
  exec 9>"$LOCK"
  flock -n 9 || refuse "another deploy is already running"

  log "deploying $SHA"
  preflight deploy
  read_branch
  fetch_and_check
  check_db_password
  plan_db

  local prev target
  prev=$(git -C "$APP" rev-parse HEAD)
  target=$(rollback_target "$prev")
  log "currently on $prev, rollback target is $target"

  run_provision

  attempt "$SHA"
  if (( ATTEMPT_RC == 0 )); then
    echo "$SHA" > "$LAST_GOOD"
    record "$SHA" deployed
    log "SUCCESS: $SHA is live and healthy"
    return 0
  fi

  log "DEPLOY FAILED (code $ATTEMPT_RC)"
  dump_diagnostics
  if [[ $target == "$SHA" ]]; then
    record "$SHA" failed-no-rollback-target
    log "NO ROLLBACK POSSIBLE: the last known good commit is the one that just failed. Manual action needed."
    exit 2
  fi

  log "ROLLING BACK to $target"
  attempt "$target"
  if (( ATTEMPT_RC == 0 )); then
    echo "$target" > "$LAST_GOOD"
    record "$SHA" "failed-rolled-back-to-$target"
    log "ROLLED BACK: the server is healthy on $target. The deploy of $SHA FAILED (this job is red on purpose)."
    exit 1
  fi
  dump_diagnostics
  record "$SHA" "failed-rollback-failed"
  log "ROLLBACK FAILED: manual action needed on the server."
  exit 2
}

# Sourcing the file (tests) defines the functions without running anything.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
