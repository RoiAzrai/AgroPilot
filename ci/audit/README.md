# Dependency audit gate

The audit jobs fail only on a **critical** advisory: the GitHub severity label
`critical`, or a CVSS score of 9.0 or more. Other findings are printed and the job
passes. The gate fails closed when it cannot decide.

| Part | Gate | Self-test (CI) |
| --- | --- | --- |
| Python services | `audit_gate.py` reads `uv audit --locked --output-format json` | `selftest_uv.sh`, in the registry-service audit job |
| Frontend | `npm audit --audit-level=critical` | `selftest_npm.sh`, in the frontend audit job |

## Python: `audit_gate.py`

`uv audit` (0.13.6, pinned in the workflows) writes no severity and no score in its
JSON. The gate therefore looks up every finding in the GitHub Advisory API: by GHSA id,
or by CVE id if there is no GHSA id. It fails closed (exit 2) when:
- uv errored,
- the report is empty or malformed,
- uv's exit code does not match the report (uv also exits 1 on some errors, with
  nothing on stdout),
- or a lookup fails or finds no severity.

## Fixtures (reports, not packages)

`fixtures/uv/*.json` were written by the real `uv audit` 0.13.6 binary, run against
`weather-service/uv.lock`. Its vulnerability service (`--service-url`) was a local fake
OSV API that reported real GitHub advisories for packages in that lockfile:

| Fixture | Finding | Gate exit |
| --- | --- | --- |
| `critical.json` | h11 `GHSA-vqfr-h8mv-ghfj` (critical, CVSS 9.1) and starlette `GHSA-f96h-pmfr-66vw` (high) | 1 |
| `high.json` | starlette `GHSA-f96h-pmfr-66vw` (high, CVSS v4 8.7, no v3 score) | 0 |
| `cve-only-critical.json` | the h11 advisory under its CVE id only (looked up with `?cve_id=`) | 1 |
| `no-lookup-id.json` | an id with no GHSA or CVE alias | 2 |
| `clean.json` | no findings | 0 |
| `empty.json`, `malformed.json` | not a report | 2 |

The locked versions are not affected by these advisories. Only the reports say they
are. Nothing vulnerable is added to any lockfile.

`fixtures/npm/*.json` are answers to npm's bulk advisory request
(`/-/npm/v1/security/advisories/bulk`), in the fields npm's arborist reads. The
self-test serves them from `fake_npm_registry.py` and runs the frontend's own command
with `--registry` pointed at it.
