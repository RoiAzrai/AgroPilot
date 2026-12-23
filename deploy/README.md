# Production deploy

> **Replaced by Docker Compose** ([compose/README.md](compose/README.md)). This page
> describes the earlier systemd deploy (`deploy.sh`). Its server no longer exists; the page
> is kept as history.

Every push to `main` runs `.github/workflows/deploy.yaml`, which calls
`.github/workflows/deploy-reusable.yaml`. It connects over SSH to the EC2 server,
clones the repo if this is a clean machine, fetches the pushed commit, copies **that
commit's** `deploy/deploy.sh` to a private folder and runs it detached (`nohup`),
streaming its log back to the job. If the SSH session drops, the deploy still finishes.

The same run is built to bring up a clean Ubuntu 26.04 instance and to redeploy a server
that has been deployed many times. The second path has run on the production server
(2026-11-30). The clean-machine path has not run on a real server yet (see
"Not yet run on a real server").

```text
EC2 (Elastic IP), Ubuntu 26.04
  frontend            :3000   (security group: see "Port 3000")
  planner-service     127.0.0.1:8002
  weather-service     127.0.0.1:8001
  registry-service    127.0.0.1:8000
  postgres:18         container agropilot-postgres, 127.0.0.1:5432, volume agropilot-pgdata
```

## What the workflow passes

| Name | Kind | Used for |
| --- | --- | --- |
| `EC2_HOST`, `EC2_SSH_KEY` | secrets | SSH |
| `POSTGRES_PASSWORD` | secret | `DATABASE_URL` in the registry's `.env`, and the container's first start |
| `AWS_S3_BUCKET`, `AWS_REGION` | repository variables | the registry's `.env` |

No AWS access keys are written anywhere: boto3 uses the instance's IAM role.

## What `deploy.sh <sha>` does, in order

1. **Input and lock.** A 40-character sha; one deploy at a time (`flock`).
2. **Preflight** (changes nothing): Ubuntu 26.04, `git`, `flock`, `sudo`, `ss`,
   passwordless sudo, a clone at `/home/ubuntu/AgroPilot`, 1500 MB free disk (plus
   2048 MB when there is no swap yet), and the three inputs above are set and valid.
3. **Branch check** (changes nothing but git's remote refs): the commit must be on
   `origin/main`. Only the optional rehearsal workflow can change that branch, through
   `~/.agropilot-deploy/allowed-branch`; every production run deletes that file.
4. **Password guard** (changes nothing): if the registry's `.env` already holds a
   PostgreSQL URL, its password must equal `POSTGRES_PASSWORD`. The database keeps
   the password it was created with, so a different secret would lock the registry out.
5. **Database plan** (changes nothing): the state table below.
6. **Provision** (the first step that changes the server):
   1. apt: `git curl ca-certificates docker.io nodejs npm`, only the missing ones
      (Ubuntu's own packages; Node 22 comes from universe).
   2. swap: a 2 GB `/swapfile` if no swap is active.
   3. uv 0.13.9 into `~/.local/bin`, if missing or another version.
   4. Python 3.12 for uv: `uv python install --no-bin 3.12` (a no-op when present,
      3 tries). It is downloaded here, so a failure ends in exit 4 before `git reset`;
      the later `uv sync` and a rollback use this interpreter.
   5. `systemctl enable --now docker`.
   6. Config files, in this order: `registry-service/.env`, `weather-service/.env`,
      `planner-service/.env`, `frontend/.env.local`, `~/.agropilot-deploy/postgres.env`,
      then the units `registry`, `weather`, `planner`, `frontend`. Each one is a heredoc
      in `deploy.sh`, written only when its content changed, after a copy of the old
      file goes to `~/.agropilot-deploy/prev/`. Then `daemon-reload` (if a unit
      changed) and `systemctl enable` for the four units.
   7. The PostgreSQL container (see "Database").
7. **Release:** `git reset --hard <sha>`, `uv sync --locked` for the three Python
   services with `UV_PYTHON=3.12` (and a check that each `.venv` is 3.12), the seed on
   a clean machine, `npm ci` (only when the lock file changed) and `npm run build`
   (every deploy, from a clean `.next`), restart `registry`, `weather`, `planner`,
   `frontend`.
8. **Health:** HTTP 200 from each service's `/health`, `GET /v1/farms` (the database)
   and the frontend on `:3000`, then a 10-second soak that fails on any automatic restart.
9. **On failure:** the last journal lines of each unit (passwords in URLs masked), then
   a rollback to the last known good commit with the same release steps.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Deployed, all services healthy. |
| 1 | Deploy failed, rolled back; the server is healthy on the last good commit. The job is red on purpose. |
| 2 | Manual action needed: the rollback failed (or there was nothing to roll back to), or provision failed and restoring its files failed too. |
| 3 | Refused before any change: bad input, another deploy running, preflight, commit not on the allowed branch, password mismatch, or the database state. |
| 4 | Provision failed. Every file it wrote was restored from `prev/`, and the app services were not restarted, so they keep running as before. Installed packages, swap, docker and the image stay. |

## Database

- Image `postgres:18`, container `agropilot-postgres`, `--restart unless-stopped`,
  published on `127.0.0.1:5432` only, named volume `agropilot-pgdata` mounted at
  `/var/lib/postgresql`. That is the `VOLUME` the 18+ images declare (PGDATA is
  `/var/lib/postgresql/18/docker`). The script checks the image declares exactly that
  volume, and that the container has exactly one mount, the named volume. Any other
  mount would put the data in an anonymous volume that a re-created container does not see.
- User `agropilot` (the container's `POSTGRES_USER`, a superuser), database `registry`,
  created with `--encoding=UTF8 --locale=C.UTF-8 --locale-provider=libc`, like the
  former native cluster. Checked after every start: `UTF8 c C.UTF-8 C.UTF-8`.
- The password reaches docker through `~/.agropilot-deploy/postgres.env` (mode 600,
  `--env-file`), never on a command line.
- `deploy.sh` never deletes a volume.

### Marker files, in `~/.agropilot-deploy/`

- `db-initialized`: the volume holds the real data. Written after a seed on a clean
  machine, or by hand in the migration runbook after a verified restore.
- `db-bootstrap-pending`: the pipeline created the volume and has not finished the seed.

### State table (checked in this order, before any change)

| | State | Action | Log line |
| --- | --- | --- | --- |
| 0 | The `docker` command exists but the daemon does not answer (`sudo docker info` fails). Checked first, because without an answer every volume and container check below reads "missing". A machine without docker goes on (it reaches F). | exit 3 | `REFUSED: docker is installed but the daemon does not answer; check with 'sudo systemctl status docker' and 'sudo docker info', start it with 'sudo systemctl start docker', then re-run (nothing was changed)` |
| A | A native `postgresql*` unit is active, or 127.0.0.1:5432 is held by something other than the container | exit 3 | `REFUSED: native postgresql is active or 127.0.0.1:5432 is in use; run the migration runbook (nothing was changed)` |
| B | `db-initialized` exists, the volume does not | exit 3 | `REFUSED: db-initialized marker exists but volume agropilot-pgdata is missing (nothing was changed)` |
| C | `db-initialized` exists, the volume exists | Start the container, or re-create it on the volume. The five registry tables must exist, otherwise exit 4. | `db: marker present, using volume agropilot-pgdata` |
| D | No `db-initialized`, and native PostgreSQL is installed or has data (`postgresql*` unit files, `/etc/postgresql`, `/var/lib/postgresql/*/main`) | exit 3 | `REFUSED: no db-initialized marker and native PostgreSQL is installed (<what was found>); will not create or seed a database (nothing was changed)` |
| E | No `db-initialized`, the volume exists, no `db-bootstrap-pending` | exit 3 | `REFUSED: volume agropilot-pgdata exists but was not created by this pipeline (no marker, no db-bootstrap-pending) (nothing was changed)` |
| F | Otherwise (clean machine, or this pipeline's unfinished bootstrap) | Write `db-bootstrap-pending`, create the volume and the container. The database must have 0 tables in `public`, otherwise exit 4. Seed with the commit's `seed_db.py`, then write `db-initialized` and delete `db-bootstrap-pending`. | `db: clean machine, the database will be created and seeded` |

After the migration, native PostgreSQL stays installed (masked). Row D therefore stops
a seed on the production server even if the marker is deleted by mistake.

## State on the server: `/home/ubuntu/.agropilot-deploy` (mode 700)

- `last-good-sha`: the last commit that passed all health checks (the rollback target).
- `history.log`: one line per deploy: time, commit, result.
- `logs/`: the full log of each deploy (newest 20 kept).
- `scripts/`: the copy of `deploy.sh` each deploy ran (newest 10 `deploy-*.sh` kept).
- `prev/`: the previous version of each config file the last provision replaced.
- `provision-journal`: the files the last provision wrote (`mode|file|backup`).
- `postgres.env`, `db-initialized`, `db-bootstrap-pending`, `allowed-branch` (rehearsal only).

## Rollback, re-run and compatibility

- **Automatic rollback** runs the release steps of the **new** script on the old
  commit. The units and `.env` files the new script wrote stay. That works because:
  - the `.env` files contain only keys that `.env.example` had at 32b7fd4. The Python
    services refuse unknown keys, so **adding a key to these heredocs breaks every
    rollback to an older commit**;
  - the units run the same `ExecStart` and `WorkingDirectory` as before P3;
  - `UV_PYTHON=3.12` is set for every `uv` call, also during a rollback.
- **Re-running an older run** in GitHub Actions uses that run's commit, workflow
  and `deploy.sh`. A re-run of a run from before this pipeline (32b7fd4 or older)
  requires native PostgreSQL to be active, so after the migration it refuses with exit 3
  and changes nothing. Only re-run runs that used this pipeline.
- **The demo** (P3): after two green deploys A and B of this pipeline, merge a commit
  C that crashes a service on startup. C's job goes red and the automatic rollback
  puts B back. Then re-run B's job: it is green, `git -C ~/AgroPilot rev-parse HEAD`
  on the server is B, and `/health` answers. Finally, revert C on `main` (a green deploy).
  Done on 2026-11-30 with one green deploy (93ffc9d) as B: C's job rolled back to it
  (exit 1), the re-run of 93ffc9d was green and the server was on 93ffc9d, and the
  revert of C on `main` deployed green.

## Recovery by exit code

- **1:** nothing to do on the server. Fix the commit and push again.
- **3:** read the `REFUSED:` line. Nothing changed.
- **4:** read the line before `PROVISION FAILED`. The config files are back to their
  previous version and the services still run. Fix the cause and re-run the job.
- **2:**
  1. EC2 SERVER: `tail -n 5 ~/.agropilot-deploy/history.log` and the newest log in
     `~/.agropilot-deploy/logs/`. If `uv sync` says `Permission denied`, look for files
     not owned by `ubuntu`: `find ~/AgroPilot ! -user ubuntu`. This happened on the first
     pipeline deploy (see "Known limits"). Fix the owner (`sudo chown -h ubuntu:ubuntu`)
     before step 4: the rollback fails at the same step until then.
  2. EC2 SERVER: `sudo docker ps --filter name=agropilot-postgres` and
     `sudo docker exec agropilot-postgres pg_isready -h 127.0.0.1 -U agropilot -d registry`.
  3. If provision left changed files: `cat ~/.agropilot-deploy/provision-journal`, and
     copy each backup from `~/.agropilot-deploy/prev/` back to the file named on its
     line (units with `sudo cp`, then `sudo systemctl daemon-reload`).
  4. Deploy the last good commit with the newest script:
     `bash "$(ls -1t ~/.agropilot-deploy/scripts/deploy-*.sh | head -n 1)" "$(cat ~/.agropilot-deploy/last-good-sha)"`
     (the workflow's environment is not there, so first `export AWS_S3_BUCKET=... AWS_REGION=...`
     and `read -rs POSTGRES_PASSWORD && export POSTGRES_PASSWORD`).

## Checking the server safely

EC2 SERVER: `bash /home/ubuntu/AgroPilot/deploy/deploy.sh --preflight` runs the
preflight and the database plan and changes nothing. Exit 0 means ready, 3 a problem
(each one is printed). It does not check the three workflow inputs.

On the production server it must print `db: marker present` and exit 0.

## Python and the frontend

- The server's system Python is 3.14. `deploy.sh` exports `UV_PYTHON=3.12`, so
  `uv sync` replaces a `.venv` built with another version. Provision installs 3.12
  with `uv python install --no-bin` first; uv prefers this managed 3.12, and the server
  has no system 3.12. The units start `.venv/bin/uvicorn` directly, so they get what `uv sync` built.
- `npm run build` runs on every deploy, from a clean `.next`. The frontend is stopped
  during the build. Server-side variables in `.env.local` are read at startup.

## Plot photos (S3)

registry-service stores plot photos in S3. The pipeline writes `AWS_S3_BUCKET` and
`AWS_REGION` (both required: without them the registry does not start). boto3 takes
credentials from the instance's IAM role (`roi-agropilot-registry`: `s3:PutObject`
and `s3:GetObject` on the bucket). Don't put `AWS_ACCESS_KEY_ID` in a `.env`, a unit or
`~/.aws` on the server: it would win over the role. `plot_photos` is created by the
registry at startup (idempotent).

## Port 3000

Port 3000 is open to `0.0.0.0/0` until the P3 review ends. Then it is to be restricted
to one /32, because the app has no authentication (see "Deviations"). 8000-8002 and
5432 listen on 127.0.0.1 and are closed in the security group.

## Migration runbook: native PostgreSQL to the container (once, before merging P3)

**Already done on the production server (2026-11-30), on the third attempt.**
- Attempt 1 failed in step 7, in `check_pg_locale` (fixed in 009d7f2). It went back to
  native with "The way back".
- Attempt 2 was interrupted in step 5 by an orderly power-off of the instance. The
  source of the power-off is unknown.
- Attempt 3 succeeded. Steps 3 and 10 below include what it changed: the registry is
  disabled in step 3 and enabled in step 10, so a restart cannot start it against an
  empty database.

The steps stay here as the record, and for a server that still runs native PostgreSQL.

Paste the commands one at a time into an interactive bash. `<P3_SHA>` is the full sha of
the p3 commit that will be merged: the head of the P3 pull request, with its checks
green. `<server>` is the Elastic IP. If p3 gets another commit before the merge and
`git diff <P3_SHA> <new sha> -- deploy/deploy.sh` is not empty, repeat step 1 and the
checks in step 12 with the new sha.

**Before you start:**
- The p3 commit is pushed and the pull request checks are green.
- Merges to `main` are frozen.
- The secret `POSTGRES_PASSWORD` is the password in the `DATABASE_URL` of the server's
  `services/registry-service/.env`. If it differs, the first deploy refuses (exit 3,
  password guard).
- The variables `AWS_S3_BUCKET` and `AWS_REGION` are set.
- You have read "Not yet run on a real server". The rehearsal is optional and was
  not run.

### Before the maintenance window (no downtime)

1. EC2 SERVER: fetch the P3 script and create the folders.
   ```bash
   cd /home/ubuntu/AgroPilot && git fetch origin p3
   P3_SHA=<P3_SHA>
   git cat-file -e "$P3_SHA^{commit}" && echo commit-ok
   mkdir -p ~/.agropilot-deploy/scripts && chmod 700 ~/.agropilot-deploy
   git show "$P3_SHA:deploy/deploy.sh" > ~/.agropilot-deploy/scripts/runbook.sh
   mkdir -p -m 700 ~/migration ~/migration/native ~/migration/container
   ```
2. EC2 SERVER: install Docker and pull the image.
   ```bash
   sudo apt-get update && sudo apt-get install -y docker.io
   systemctl is-enabled docker
   sudo docker pull postgres:18
   ```
   Expect `enabled`. On the production server apt could not reach
   `security.ubuntu.com` over IPv6; it was run with `-o Acquire::ForceIPv4=true`.

### Maintenance window

3. EC2 SERVER: stop writes. `disable` also keeps the registry down if the server
   restarts during the window.
   ```bash
   sudo systemctl disable --now registry
   systemctl is-active registry
   systemctl is-enabled registry
   ```
   Expect `inactive` and `disabled`.
4. EC2 SERVER: baseline from native. Each table sorted by its key in byte order
   (`COLLATE "C"`), floats printed the same way on both sides.
   ```bash
   cd /
   for tk in crops:id soils:id emitters:id farms:id plots:id plot_photos:plot_id; do
     t=${tk%%:*}; k=${tk##*:}
     sudo -u postgres env PGOPTIONS='-c extra_float_digits=1' psql -X -q -v ON_ERROR_STOP=1 -P pager=off -d registry \
       -c "COPY (SELECT * FROM $t ORDER BY $k COLLATE \"C\") TO STDOUT" > ~/migration/native/$t.tsv || echo "FAILED: $t"
   done
   sudo -u postgres psql -X -At -v ON_ERROR_STOP=1 -P pager=off -d registry \
     -c "SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename COLLATE \"C\"" > ~/migration/native/tables.txt
   sudo -u postgres psql -X -At -v ON_ERROR_STOP=1 -P pager=off -d registry \
     -c "SELECT sequencename || ' ' || coalesce(last_value::text, 'null') FROM pg_sequences WHERE schemaname = 'public' ORDER BY sequencename COLLATE \"C\"" > ~/migration/native/sequences.txt
   wc -l ~/migration/native/*
   ```
   Expect no `FAILED`, and 6 lines in `tables.txt`.
5. EC2 SERVER: dump, and check that the dump is readable.
   ```bash
   sudo -u postgres pg_dump -Fc -d registry > ~/migration/pre-p3.dump
   pg_restore -l ~/migration/pre-p3.dump > ~/migration/pre-p3.toc
   grep -c ' TABLE public ' ~/migration/pre-p3.toc
   grep -c ' TABLE DATA public ' ~/migration/pre-p3.toc
   sha256sum ~/migration/pre-p3.dump
   ```
   Expect 6 and 6.

   LAPTOP: keep a copy and compare the checksum with the server's.
   ```bash
   scp -i ~/.ssh/agropilot-key.pem ubuntu@<server>:migration/pre-p3.dump ./pre-p3-$(date +%F).dump
   sha256sum ./pre-p3-*.dump
   ```
6. EC2 SERVER: stop native PostgreSQL so nothing can start it again (no app unit
   depends on it). It stays installed: that blocks a seed (state D).
   ```bash
   sudo systemctl disable --now postgresql
   sudo systemctl mask postgresql postgresql@18-main
   systemctl list-units --all --no-pager 'postgresql*'
   sudo ss -ltnp 'sport = :5432'
   ```
   Expect the units `masked` or `inactive`, and nothing on 5432.
7. EC2 SERVER: start the container. The script reads user, password and database
   from the registry's current `.env`; nothing is typed, and the password is not printed.
   ```bash
   bash ~/.agropilot-deploy/scripts/runbook.sh --start-db
   sudo docker inspect -f '{{json .Mounts}}' agropilot-postgres
   ```
   Expect the line `db: container ready: user=agropilot db=registry ...`, and one mount:
   volume `agropilot-pgdata` at `/var/lib/postgresql`.
8. EC2 SERVER: restore in one transaction.
   ```bash
   sudo docker exec -i agropilot-postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --single-transaction --exit-on-error' < ~/migration/pre-p3.dump && echo restore-ok
   ```
9. EC2 SERVER: the same export from the container, then compare.
   ```bash
   for tk in crops:id soils:id emitters:id farms:id plots:id plot_photos:plot_id; do
     t=${tk%%:*}; k=${tk##*:}
     sudo docker exec -e PGOPTIONS='-c extra_float_digits=1' agropilot-postgres psql -X -q -v ON_ERROR_STOP=1 -P pager=off -U agropilot -d registry \
       -c "COPY (SELECT * FROM $t ORDER BY $k COLLATE \"C\") TO STDOUT" > ~/migration/container/$t.tsv || echo "FAILED: $t"
   done
   sudo docker exec agropilot-postgres psql -X -At -v ON_ERROR_STOP=1 -P pager=off -U agropilot -d registry \
     -c "SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename COLLATE \"C\"" > ~/migration/container/tables.txt
   sudo docker exec agropilot-postgres psql -X -At -v ON_ERROR_STOP=1 -P pager=off -U agropilot -d registry \
     -c "SELECT sequencename || ' ' || coalesce(last_value::text, 'null') FROM pg_sequences WHERE schemaname = 'public' ORDER BY sequencename COLLATE \"C\"" > ~/migration/container/sequences.txt
   diff -r ~/migration/native ~/migration/container && echo IDENTICAL
   ```
   Expect `IDENTICAL`. Anything else: stop and use "The way back".
10. EC2 SERVER: mark the volume as the real data and start the registry (still the old code).
    ```bash
    touch ~/.agropilot-deploy/db-initialized
    sudo systemctl enable --now registry
    systemctl is-enabled registry
    sleep 5
    curl -s -o /dev/null -w 'health %{http_code}\n' http://127.0.0.1:8000/health
    curl -s http://127.0.0.1:8000/v1/farms | python3 -c 'import json, sys; print("farms", len(json.load(sys.stdin)))'
    wc -l < ~/migration/native/farms.tsv
    for p in $(sudo docker exec agropilot-postgres psql -X -At -U agropilot -d registry -c 'SELECT plot_id FROM plot_photos ORDER BY plot_id COLLATE "C"'); do
      curl -s -o /dev/null -w "photo $p %{http_code} %{content_type}\n" "http://127.0.0.1:8000/v1/plots/$p/photo"
    done
    curl -s -o /dev/null -w 'frontend %{http_code}\n' http://127.0.0.1:3000/
    ```
    Expect `enabled`, health 200, the same farm count twice, every photo `200 image/...`,
    frontend 200.
11. EC2 SERVER: a controlled reboot, to prove the state survives one before the merge.
    ```bash
    sudo reboot
    ```
    After reconnecting:
    ```bash
    systemctl is-active postgresql docker registry weather planner frontend
    sudo docker ps --filter name=agropilot-postgres --format '{{.Names}} {{.Status}}'
    sleep 30
    curl -s http://127.0.0.1:8000/v1/farms | python3 -c 'import json, sys; print("farms", len(json.load(sys.stdin)))'
    ```
    Expect `inactive` for postgresql, `active` for the rest, the container `Up`, and the
    same farm count. The old registry unit has no `After=docker.service`: if it starts
    first, it answers 503 until the database is up, then recovers on its own.
12. **Stable state:** the old code on the container. A push to `main` now would run the
    old script, which refuses (exit 3, native PostgreSQL not active). Keep merges frozen.
    EC2 SERVER: the checks the first deploy will make (they change nothing).
    ```bash
    bash ~/.agropilot-deploy/scripts/runbook.sh --preflight; echo "exit $?"
    cat ~/.agropilot-deploy/last-good-sha
    ```
    Expect `db: marker present` and `exit 0`. `last-good-sha` should be the full sha of
    32b7fd4. It is the target of the automatic rollback if the first deploy fails.
13. Merge P3 and watch the deploy job. Expect `db: marker present` and green.

### The way back

**Before step 10** (the registry was stopped, so nothing was written to the container):

1. EC2 SERVER: back to native.
   ```bash
   sudo docker stop agropilot-postgres
   sudo docker update --restart=no agropilot-postgres
   sudo systemctl unmask postgresql postgresql@18-main
   sudo systemctl enable --now postgresql
   rm -f ~/.agropilot-deploy/db-initialized
   sudo systemctl enable --now registry
   ```
2. EC2 SERVER: prove native still holds the baseline.
   ```bash
   mkdir -p -m 700 ~/migration/native-after
   cd /
   for tk in crops:id soils:id emitters:id farms:id plots:id plot_photos:plot_id; do
     t=${tk%%:*}; k=${tk##*:}
     sudo -u postgres env PGOPTIONS='-c extra_float_digits=1' psql -X -q -v ON_ERROR_STOP=1 -P pager=off -d registry \
       -c "COPY (SELECT * FROM $t ORDER BY $k COLLATE \"C\") TO STDOUT" > ~/migration/native-after/$t.tsv || echo "FAILED: $t"
   done
   for t in crops soils emitters farms plots plot_photos; do cmp ~/migration/native/$t.tsv ~/migration/native-after/$t.tsv && echo "same $t"; done
   ```
   Expect `same` for all six.
3. EC2 SERVER: **cleanup, so a second attempt can run.** `--start-db` refuses an existing container
   or volume, and the script never deletes a volume. Do this by hand, and **only when all
   three hold:** (a) native PostgreSQL is running and the registry answers on it (step 1),
   (b) step 2 printed `same` for all six tables, (c) `pre-p3.dump` was verified
   (step 5: 6 + 6 entries, and the laptop copy has the same sha256).
   ```bash
   sudo docker rm agropilot-postgres
   sudo docker volume rm agropilot-pgdata
   rm -f ~/.agropilot-deploy/postgres.env
   mv ~/migration ~/migration-attempt-1
   ```
   A new attempt starts again at step 1.

**After step 10** (the container may hold new writes): EC2 SERVER: first dump the
container, then restore into native. Native and the container are both 18, so the dump
is readable.
```bash
sudo systemctl stop registry
sudo docker exec agropilot-postgres pg_dump -Fc -U agropilot -d registry > ~/migration/after-migration.dump
sudo docker stop agropilot-postgres
sudo docker update --restart=no agropilot-postgres
sudo systemctl unmask postgresql postgresql@18-main
sudo systemctl enable --now postgresql
sudo -u postgres pg_restore --clean --if-exists --no-owner --role=agropilot -d registry < ~/migration/after-migration.dump && echo restore-ok
rm -f ~/.agropilot-deploy/db-initialized
sudo systemctl enable --now registry
```
If P3 was already merged, the code must go back too: re-run the deploy job of 32b7fd4
(its preflight now sees native PostgreSQL active). The container and its volume stay
until you delete them by hand.

## Rehearsal (optional, not performed)

P3 does not require a rehearsal, and none was run for this pipeline (judgment log 54).
This section stays for a later change to `deploy.sh`. Nothing else in this file depends
on it.

The rehearsal runs this pipeline against a temporary instance:
- Ubuntu 26.04, `roi-` prefix, **no IAM role**;
- security group: 22 from your IP only;
- secrets `REHEARSAL_EC2_HOST`, `REHEARSAL_EC2_SSH_KEY`, `REHEARSAL_POSTGRES_PASSWORD`;
- variable `REHEARSAL_AWS_S3_BUCKET` (the name of a bucket that does not exist).

`deploy-rehearsal.yaml` exists only on the throwaway branch `p3-rehearsal` (p3 plus one
commit). It calls `deploy-reusable.yaml` with `rehearsal: true`. The reusable workflow
refuses to run if the rehearsal host is empty or equals `EC2_HOST`. It deploys
`vars.REHEARSAL_TARGET_SHA` when that variable is set, otherwise the pushed commit. The
script always comes from the pushed commit. A push of an old commit would not work
instead: that commit has no rehearsal workflow, and `workflow_dispatch` needs the
workflow on the default branch.

Each run is a push to `p3-rehearsal` or a re-run of the last job, unless the table says otherwise.

| Run | Preparation (on the rehearsal server unless noted) | Expected |
| --- | --- | --- |
| R1 | Clean instance. Push `p3-rehearsal`. | Green in one run. Log: `packages: installing`, `swap: creating`, `db: clean machine`, `db: seeding`. `swapon --show` lists `/swapfile`. One mount; `sudo docker volume ls -qf dangling=true` is empty. `systemctl is-enabled registry weather planner frontend` all `enabled`. |
| R2 | Re-run R1. | Green. `db: marker present`, no `wrote` lines, no seed. |
| R2b | `curl -s -X POST http://127.0.0.1:8000/v1/farms -H 'Content-Type: application/json' -d '{"name": "persist-check"}'`, then `sudo docker rm -f agropilot-postgres`. Re-run. | Green. `db: started container`. `persist-check` is still in `GET /v1/farms`. No seed. |
| R3 | LAPTOP: set the variable `REHEARSAL_TARGET_SHA` to the full sha of 32b7fd4, then `git commit --allow-empty -m "rehearsal: R3"` on `p3-rehearsal` and push. | Green. `git -C ~/AgroPilot rev-parse HEAD` is 32b7fd4: the old code runs with this pipeline's units and `.env` files. |
| R4 | LAPTOP: delete `REHEARSAL_TARGET_SHA`. Commit to `p3-rehearsal` only a change that crashes the registry at startup (for example `raise SystemExit(1)` at the top of `main.py`) and push. | Exit 1. `ROLLING BACK to <32b7fd4>`, then `ROLLED BACK`. HEAD is 32b7fd4, `/health` 200. This is the "first P3 deploy fails" case. |
| R5 | Recreate the three venvs with 3.14, like production: `for d in registry-service weather-service planner-service; do (cd ~/AgroPilot/services/$d && UV_PYTHON=3.14 ~/.local/bin/uv sync --locked); done`, `sudo systemctl restart registry weather planner`, and `~/AgroPilot/services/registry-service/.venv/bin/python --version` shows 3.14. LAPTOP: revert the R4 commit and push. | Green. Log: `uv sync: ... (Python 3.12)`. Each `.venv/bin/python --version` is 3.12, and `sudo readlink /proc/$(systemctl show -p MainPID --value registry)/exe` points to a 3.12 interpreter. This is the first production deploy. |
| R6-i | `sudo docker rm -f agropilot-postgres && sudo docker volume rm agropilot-pgdata` (the marker stays). Re-run. | Exit 3, line B. Then `rm ~/.agropilot-deploy/db-initialized`, re-run: green with a seed. |
| R6-ii | `sudo docker rm -f agropilot-postgres && rm ~/.agropilot-deploy/db-initialized` (the volume stays, no pending file). Re-run. | Exit 3, line E. Then `sudo docker volume rm agropilot-pgdata`, re-run: green with a seed. |
| R6-iii | `sudo docker rm -f agropilot-postgres && sudo docker volume rm agropilot-pgdata && rm -f ~/.agropilot-deploy/db-initialized ~/.agropilot-deploy/db-bootstrap-pending`. Install native without starting it: `printf '#!/bin/sh\nexit 101\n' \| sudo tee /usr/sbin/policy-rc.d >/dev/null && sudo chmod +x /usr/sbin/policy-rc.d && sudo apt-get install -y postgresql; sudo rm -f /usr/sbin/policy-rc.d; sudo systemctl disable --now postgresql`. Check that `systemctl list-units --state=active --no-pager 'postgresql*'` lists nothing and `sudo ss -ltn 'sport = :5432'` is empty. Re-run. | Exit 3 with exactly `REFUSED: no db-initialized marker and native PostgreSQL is installed (postgresql systemd units /etc/postgresql /var/lib/postgresql/*/main); will not create or seed a database (nothing was changed)`. Line A does not appear. `sudo docker volume ls -q` has no `agropilot-pgdata`, and HEAD is unchanged. |
| R6-iv | Continue from R6-iii: `sudo systemctl start postgresql`. Re-run. | Exit 3, line A. Then `sudo apt-get purge -y 'postgresql*' && sudo rm -rf /etc/postgresql /var/lib/postgresql`, re-run: green with a seed. This proves the native install was the cause in R6-iii. |
| R7 | `sudo reboot`. No deploy. | All four units `active`, the container `Up`, `GET /v1/farms` 200 with the same data. |
| R8 | Note `systemctl show -p ExecMainPID --value registry weather planner frontend`. Then `echo '# r8' >> ~/AgroPilot/services/registry-service/.env`, `echo '# r8' \| sudo tee -a /etc/systemd/system/weather.service >/dev/null`, `sudo chattr +i /etc/systemd/system/weather.service`. Re-run. | Exit 4. Log, in order: `wrote .../registry-service/.env` (1st in the write order), `could not write /etc/systemd/system/weather.service` (7th), `restored .../registry-service/.env from .../prev/...`, `PROVISION FAILED: the files it wrote were restored from their backups; the app services were not restarted.` `tail -n 1` of the registry `.env` is `# r8` again. The four ExecMainPIDs are unchanged. Then `sudo chattr -i /etc/systemd/system/weather.service`, re-run: green, and neither file ends with `# r8`. |

**Cleanup:**
- AWS: terminate the instance and delete its `roi-` security group and key pair.
- GitHub: delete the `p3-rehearsal` branch, the `REHEARSAL_*` secrets and variables, and `REHEARSAL_TARGET_SHA`.

## Not yet run on a real server

`deploy.sh` has no automated tests.

Run on the production server (2026-11-30):
- **The existing-server path.** The Python 3.12 `.venv`s are in use there.
- **The first pipeline deploy (merge 93ffc9d) failed.** Files in `registry-service`,
  mostly in `.venv`, were owned by root (origin unknown). `uv sync` stopped with
  `Permission denied`, and the rollback failed at the same step (exit 2). After a manual
  `chown` and a rebuild of the registry `.venv`, the re-run was green.
- **The automatic rollback (exit 1) ran successfully** in the demo. Re-running the last
  green deploy restored its commit, and the reverted `main` deployed green.

Still not run on a real server:
- **The clean-machine path:** apt, swap, uv, Docker, state F (new volume, seed, markers),
  and the clone done by the workflow.
- Exit 4 (provision restores its files), and the refusals B, D and E.
- A separate reboot test after a pipeline deploy. The reboot in runbook step 11 was before
  the first pipeline deploy, with the old code.

Checked on a laptop only, with dummy values (2026-11-30):
- `bash -n deploy/deploy.sh`.
- The `.env` files that `deploy.sh` writes load in the settings of all three services,
  both at p3 and at 32b7fd4 (the rollback case).
- The password guard reads back a password with `/` and `@` in it.
- `UV_PYTHON=3.12 uv sync --locked` replaces a 3.14 `.venv`.

## Deviations from the task (state them in the PR)

- **Port 3000** is open to the internet (`0.0.0.0/0`) until the P3 review ends. Then it
  is to be restricted to one /32. Reason: there is no authentication, so anyone can change
  the data and upload photos to S3, and the role has no `s3:DeleteObject` to clean up.
- **IAM role name:** `roi-agropilot-registry`, not `agropilot-registry`.
- **The registry connects as a database superuser:** `agropilot` is the container's
  `POSTGRES_USER`. There is no second, less privileged role.

## Known limits

- appleboy/ssh-action sends the `export` lines, including `POSTGRES_PASSWORD`, as part of
  the SSH command. On the server the value is in the argv of the session's shell while the
  deploy runs. The server has one login user (`ubuntu`, which can read the `.env`
  anyway), but local system accounts can list processes.
- The frontend is down while it builds (every deploy), and the other services for a few
  seconds while they restart.
- The units and `.env` files are generated by `deploy.sh`. Edits made by hand on the
  server are overwritten on the next deploy.
- `uv sync --locked` installs the dev dependency group too (as before P3).
- No automatic schema migrations. No notifications: check the GitHub Actions job.
- `deploy.sh` does not check file ownership. A file in the repo that `ubuntu` cannot
  delete stops `uv sync`, and the rollback then fails at the same step (exit 2). See
  "Recovery by exit code".
- `deploy.sh` does not force IPv4 for apt. On the production server apt could not reach
  `security.ubuntu.com` over IPv6. It did not matter for the deploys, because all
  packages were already installed.
