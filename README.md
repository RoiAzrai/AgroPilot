# AgroPilot

AgroPilot tells a grower whether to water a plot today, how many litres, and for how
long. It shows a 7-day irrigation plan based on the weather forecast.

**Contents:** [Features](#features) | [Architecture](#architecture) |
[AWS](#aws-ec2-and-s3) | [Plot photos](#plot-photos-s3) | [CI](#ci-every-pull-request) |
[CD](#cd-every-merge-to-main) | [Production](#proven-in-production) |
[Requirements](#p3-requirements) | [Run locally](#run-locally) | [Limits](#known-limits)

## Features

| Area | What the user can do or see |
| --- | --- |
| Farms and plots | See farms and plots, add a farm, add a plot (with "use my location"), delete a plot |
| Today | "Water for ... minutes" or "No irrigation today" |
| Plan | 7-day irrigation plan for the plot |
| Soil water | Estimate the soil water level from the last irrigation date |
| Photos | Upload and view one photo per plot |
| Service status | See whether the backend services are up |

The API also edits farms and plots, and serves the crop, soil and emitter catalogues.

## Architecture

```text
Browser
   |
   v
frontend :3000
   |
   +--> registry-service :8000 --+--> PostgreSQL :5432
   |                             +--> AWS S3 (photos)
   |
   +--> planner-service :8002 ---+--> registry-service
                                 +--> weather-service :8001 --> Open-Meteo
```

The frontend also calls weather-service for the status line.

| Service | Technology | Job |
| --- | --- | --- |
| [frontend](services/frontend/README.md) | Next.js | Web UI. The browser never calls the backend directly. |
| [registry-service](services/registry-service/README.md) | Python, FastAPI | Farms, plots, catalogues, photos |
| [weather-service](services/weather-service/README.md) | Python, FastAPI | Daily ET0 (water evaporation estimate) and rain. Caches the forecast and retries. |
| [planner-service](services/planner-service/README.md) | Python, FastAPI | Calculates the irrigation plan |

**When the forecast provider is down:** a forecast up to 24 hours old is still served and
marked as stale. After that the service returns an error instead of old data.

## AWS: EC2 and S3

```text
GitHub Actions
   |  SSH (port 22)
   v
+--- EC2 server (Ubuntu 26.04, Elastic IP) --------------+
|                                                        |
|  Open to the internet:  frontend :3000                 |
|                                                        |
|  127.0.0.1 only:        registry :8000                 |
|                         weather  :8001                 |
|                         planner  :8002                 |
|                         PostgreSQL :5432 (Docker)      |
|                                                        |
+--------------------------------------------------------+
   |  IAM role (no access keys)
   v
S3 bucket (plot photos)
```

| Part | How we use it |
| --- | --- |
| EC2 | One server runs the whole system. `systemd` runs the four services. |
| Elastic IP | A fixed public address |
| Security group | Ports 22 and 3000 and ping (ICMP) are open. No rule for 8000-8002 or 5432. Port 3000 is open to everyone until the P3 review ends. |
| IAM role | `roi-agropilot-registry`, allowed only `s3:PutObject` and `s3:GetObject` on the bucket |
| PostgreSQL | Official `postgres:18` container. The data is in the volume `agropilot-pgdata`. |

## Plot photos (S3)

```text
Upload:  browser -> frontend -> registry -> S3
                                   |
                                   +-> database keeps the file key and type

View:    browser <- frontend <- registry <- S3
```

- JPEG, PNG or WebP, up to 5 MB. A new upload replaces the old photo.
- The database is updated only after S3 accepted the file.
- Deleting a plot does not delete the file in S3 (the role cannot delete).

| Response | Meaning |
| --- | --- |
| `201` | Success: the photo was saved |
| `404` | Client error: no such plot, or the plot has no photo |
| `422` | Client error: invalid file |
| `503` | Server error: photo storage is unavailable |

## CI: every pull request

Nine checks run in GitHub Actions on every pull request into `main`:

```text
Pull request
   |
   +--> registry-service : test, audit
   +--> weather-service  : test, audit
   +--> planner-service  : test, audit
   +--> frontend         : lint + unit tests + build, audit, Playwright
```

### API tests

| Service | Tests | Branch coverage | Required minimum |
| --- | --- | --- | --- |
| registry-service | 466 | 100% | 100% |
| weather-service | 283 | 100% | 100% |
| planner-service | 486 | 100% | 100% |

Test counts are as of the P3 submission.

- Run in parallel and in random order, with isolated test data.
- Check the returned content, not only the status code.
- Simulate failures: database, Open-Meteo and other services.
- Never call Open-Meteo or AWS.
- The HTML coverage report is saved even when tests fail.

### UI test (Playwright)

```text
open /  ->  open "North block"  ->  see today's recommendation
```

It runs the real services in Chromium, with SQLite and a fake Open-Meteo. Before the
test, North block's planting date is moved into its growing season.

### Dependency audit

- The build fails **only** on a critical vulnerability (label `critical`, or CVSS 9.0+).
- Other findings are printed.
- Sample reports prove the rule: critical fails, high passes. This runs for
  registry-service and the frontend.
- Details: [ci/audit](ci/audit/README.md).

### Photo tests without AWS (moto)

[moto](https://docs.getmoto.org/en/latest/) fakes S3 inside the tests.

| Proven by the tests | Not proven |
| --- | --- |
| The right file is saved under the right key | The real bucket and IAM role work |
| Unknown plot, invalid file and S3 failures are handled | The network and certificates work |
| Real AWS requests are blocked, also on a laptop with AWS credentials | Real S3 speed and behaviour |

## CD: every merge to `main`

```text
Merge to main
   |
   v
GitHub Actions --SSH--> EC2: deploy/deploy.sh
   |
   v
1. Check the server and the inputs
2. Install what is missing, write .env files and services
3. Start PostgreSQL in Docker
4. Check out this commit, install dependencies, build
5. Restart the four services
6. Health checks, then watch for 10 seconds
   |
   +-- healthy --> SUCCESS (green job)
   |
   +-- failed  --> roll back to the last good commit (red job)
                     |
                     +-- rollback also fails --> manual repair
```

- One run is built to set up a clean server and to update an existing one.
- Only one deploy runs at a time.
- **Go back to an earlier version:** re-run an earlier green `deploy` run in the Actions
  tab. The server returns to that commit, and `main` does not change.

| GitHub setting | Type |
| --- | --- |
| `EC2_HOST`, `EC2_SSH_KEY`, `POSTGRES_PASSWORD` | Actions secrets |
| `AWS_S3_BUCKET`, `AWS_REGION` | Actions variables |

Before the first run, the server needs SSH access as `ubuntu` with passwordless `sudo`,
the IAM role and the security group. Exit codes and recovery:
[deploy/README.md](deploy/README.md).

## Proven in production

### Rollback demo (30 November 2026)

```text
Deploy a broken weather-service  -> health check fails
                                 -> automatic rollback  (server healthy)
Re-run the last green deploy     -> green, same commit, health checks pass
Revert the broken change         -> next deploy green
```

The website was opened on port 3000, and North block showed that day's plan.

### Problems we hit

| Problem | What happened | Fix |
| --- | --- | --- |
| Moving the database into Docker, attempt 1 | A bug in the database check. We returned to the old database with no data loss. | Fixed in the script and tested |
| Attempt 2 | The server was powered off during the move (source unknown). Nothing was moved. | Attempt 3 succeeded. The registry was disabled during the move. |
| First deploy | Some server files belonged to `root`. Deploy and rollback both failed, and photos returned `503` (server error). | Fixed the file ownership by hand and re-ran the deploy |

Full evidence: [pull request 15](https://github.com/RoiAzrai/AgroPilot/pull/15).

## P3 requirements

| Requirement | Status |
| --- | --- |
| Tests on every pull request, deploy on merge to `main` | Done |
| One run sets up a clean server | Built, **not tested on a real server** |
| The same run updates a server deployed many times | Used on our existing server |
| PostgreSQL in Docker, named volume, password in an Actions secret | Done |
| Each service gets its own `.env` on every run | Done |
| Deploy the exact commit; an older run can be re-run | Done, shown in the demo |
| A service that does not become healthy fails the deploy | Done, shown in the demo |
| Frontend open on port 3000 | Done (open until the review ends) |
| S3 through an IAM role, no access keys | Done. The role name differs. |
| API tests with branch coverage and `fail_under` | Done: 100% |
| One Playwright test in its own CI job | Done |
| Audit fails only on critical, with proof | Done |
| Bonus: photo tests with moto | Done |

## Run locally

First set up each service as its README describes (`.env` file, and a database for the
registry). Then, from the repository root, start each in its own terminal:

```bash
(cd services/registry-service && uv run uvicorn main:app --port 8000)
```

```bash
(cd services/weather-service && uv run uvicorn main:app --port 8001)
```

```bash
(cd services/planner-service && uv run uvicorn main:app --port 8002)
```

For the frontend, create `.env.local` from `.env.example`, then:

```bash
(cd services/frontend && npm install && npm run dev)
```

Open http://localhost:3000. Run a backend service's tests from its folder with
`uv run pytest -n auto --cov`.

## Known limits

- The app has no login.
- The deploy script does not check file ownership on the server.
- Each deploy causes a short downtime.
- No automatic database schema changes, and no notifications.
- The registry connects to PostgreSQL as the container's superuser.

Design decisions: [docs/judgment-log.md](docs/judgment-log.md).
