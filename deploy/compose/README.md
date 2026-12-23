# Deploy with Docker Compose

Every push to `main` runs `.github/workflows/deploy.yaml`: it builds the four images
(tag = the commit sha), then runs `deploy-compose.sh`, which copies `compose.yaml`,
`server.sh` and the env files to the server and runs `server.sh`
there. The server needs no git clone.

```text
~/agropilot-stack/
  releases/<time>-<tag>/   compose.yaml, .env files, deploy.log
  last-good-release        the rollback target
  db-initialized           the volume holds data: never create or seed it again
```

The server's compose command is always explicit, so `compose.override.yaml` is never used:

```bash
cd ~/agropilot-stack/releases/$(cat ~/agropilot-stack/last-good-release)
sudo docker compose -p agropilot -f compose.yaml ps
```

## Settings

| Name | Kind |
| --- | --- |
| `EC2_HOST`, `EC2_SSH_KEY`, `POSTGRES_PASSWORD` | Actions secrets |
| `AWS_S3_BUCKET`, `AWS_REGION` | Actions variables |
| `DOCKERHUB_TOKEN` | secret of the `dockerhub` environment (main only) |

The other values are written by `deploy-compose.sh`. `POSTGRES_PASSWORD` must be URL-safe
(for example `openssl rand -hex 24`). Changing it does
not change the password inside the database: the deploy then fails before it replaces
any service.

The server needs: user `ubuntu` with passwordless `sudo`; for photos, the IAM role and an
IMDS hop limit of 2.

## What `server.sh` does

1. Installs `docker.io` and `docker-compose-v2`, if missing.
2. Checks free disk, pulls the images, starts `db` and logs in with the password.
3. Seeds only a new, empty database. A server that had data is never seeded.
4. `docker compose up -d --wait`, then `GET /v1/farms` and one stored photo from S3.
5. On success: records the release and removes older images. On failure: starts the last
   good release again.

The data is in the volume `agropilot_pgdata18`. Never run `down -v`: it deletes it.

| Exit | Meaning |
| --- | --- |
| 0 | Deployed and healthy |
| 1 | Failed: rolled back, or the running services were not replaced |
| 2 | Manual action needed: no release to roll back to, or the rollback failed |
| 3 | Refused before any change |

If S3 itself is down, the photo check fails for the new release and for the old one, so
the result is 2 although the services run.

## By hand

With `IMAGE_TAG`, `POSTGRES_PASSWORD`, `AWS_S3_BUCKET` and `AWS_REGION` exported:

```bash
deploy/compose/deploy-compose.sh <host> <ssh key path>
```

## Local development

`docker compose up` uses `compose.yaml` and `compose.override.yaml`. The root `.env`
needs `POSTGRES_PASSWORD` (letters and digits), `DOCKERHUB_USER` and `IMAGE_TAG`. The
database is the volume `agropilot_pgdata18`. Seed it once:

```bash
docker compose up -d --wait db
docker compose run --rm --no-deps registry python seed_db.py
```
