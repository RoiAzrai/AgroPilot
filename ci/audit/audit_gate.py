#!/usr/bin/env python3
"""Fail a Python dependency audit only on critical advisories. Standard library only.

    uv audit --locked --output-format json > report.json; rc=$?
    python3 ci/audit/audit_gate.py report.json --uv-exit-code "$rc"

A finding is critical when its GitHub advisory has the severity label "critical" or a
CVSS score of 9.0 or more. `uv audit` (0.13.6) puts no severity or score in its JSON, so
every finding is looked up by id in the GitHub Advisory API: a GHSA id directly, else a
CVE id through ?cve_id=. GITHUB_TOKEN, if set, raises the API rate limit.

Exit codes:
  0  no critical finding (all findings are printed)
  1  at least one critical finding
  2  cannot decide, so fail closed: uv errored, the report is empty or malformed, the
     exit code does not match the report, or a lookup failed or found no severity

Facts this relies on (uv 0.13.6, verified in its source and by running it):
- The report is crates/uv-audit-operations/src/json.rs: schema.version "preview",
  summary, vulnerabilities[] (dependency, id, display_id, aliases, ...), adverse_statuses[].
- Exit 0 = no vulnerabilities; 1 = vulnerabilities found, but ALSO some user errors
  (e.g. no uv.lock with --locked, with nothing on stdout); 2 = unexpected error.
"""

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_API = "https://api.github.com"
CRITICAL_SCORE = 9.0
SEVERITIES = {"low", "medium", "moderate", "high", "critical"}
TIMEOUT_SECONDS = 15
ATTEMPTS = 3

PASS, CRITICAL, UNDECIDED = 0, 1, 2


class GateError(Exception):
    """The gate cannot decide; the caller fails closed."""


def load_report(path: str) -> dict:
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except OSError as exc:
        raise GateError(f"cannot read the report: {exc}") from None
    if not text.strip():
        raise GateError("the report is empty")
    try:
        report = json.loads(text)
    except json.JSONDecodeError as exc:
        raise GateError(f"the report is not JSON: {exc}") from None
    validate(report)
    return report


def _expect(condition: bool, what: str) -> None:
    if not condition:
        raise GateError(f"unexpected report format: {what}")


def validate(report: object) -> None:
    _expect(isinstance(report, dict), "top level is not an object")
    schema = report.get("schema")
    _expect(isinstance(schema, dict) and schema.get("version") == "preview",
            "schema.version is not 'preview' (the uv JSON schema changed; review this gate)")
    summary = report.get("summary")
    _expect(isinstance(summary, dict), "summary is missing")
    vulns = report.get("vulnerabilities")
    statuses = report.get("adverse_statuses")
    _expect(isinstance(vulns, list), "vulnerabilities is not a list")
    _expect(isinstance(statuses, list), "adverse_statuses is not a list")
    for key, items in (("vulnerabilities", vulns), ("adverse_statuses", statuses)):
        count = summary.get(key)
        _expect(isinstance(count, int) and not isinstance(count, bool) and count == len(items),
                f"summary.{key} does not match the list")
    for vuln in vulns:
        _expect(isinstance(vuln, dict), "a vulnerability is not an object")
        dep = vuln.get("dependency")
        _expect(isinstance(dep, dict) and isinstance(dep.get("name"), str)
                and isinstance(dep.get("version"), str), "a vulnerability has no dependency")
        _expect(isinstance(vuln.get("id"), str) and vuln["id"], "a vulnerability has no id")
        aliases = vuln.get("aliases")
        _expect(isinstance(aliases, list) and all(isinstance(a, str) for a in aliases),
                "a vulnerability has bad aliases")


def check_exit_code(uv_exit_code: int, report: dict) -> None:
    found = len(report["vulnerabilities"])
    if uv_exit_code == 0 and found == 0:
        return
    if uv_exit_code == 1 and found > 0:
        return
    raise GateError(
        f"uv audit exit code {uv_exit_code} does not match a report with {found} "
        "vulnerabilities (exit 1 with no findings is a uv error; 2 or more is an error)"
    )


def _get_json(url: str):
    """GET url as JSON. Returns None on 404. Raises GateError on anything else."""
    headers = {
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "agropilot-audit-gate",
    }
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    last = "no attempt"
    for attempt in range(1, ATTEMPTS + 1):
        request = urllib.request.Request(url, headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
                return json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return None
            last = f"HTTP {exc.code}"
            if exc.code < 500:  # 403/429 rate limit, 401 bad token, ...: retrying won't help
                break
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            last = f"{type(exc).__name__}: {getattr(exc, 'reason', exc)}"
        except json.JSONDecodeError:
            last = "the answer is not JSON"
            break
        if attempt < ATTEMPTS:
            time.sleep(attempt)
    raise GateError(f"advisory lookup failed for {url}: {last}")


def _scores(advisory: dict) -> list[float]:
    found = []
    cvss = advisory.get("cvss")
    if isinstance(cvss, dict):
        found.append(cvss.get("score"))
    severities = advisory.get("cvss_severities")
    if isinstance(severities, dict):
        for version in ("cvss_v3", "cvss_v4"):
            entry = severities.get(version)
            if isinstance(entry, dict):
                found.append(entry.get("score"))
    # GitHub uses null or 0.0 for "no score".
    return [float(s) for s in found if isinstance(s, (int, float)) and not isinstance(s, bool) and s > 0]


def _rating(advisory: object, source: str) -> tuple[str, float | None, str]:
    if not isinstance(advisory, dict):
        raise GateError(f"advisory lookup returned no advisory object for {source}")
    severity = advisory.get("severity")
    scores = _scores(advisory)
    best = max(scores) if scores else None
    if severity not in SEVERITIES and best is None:
        raise GateError(f"advisory {source} has no usable severity ({severity!r}) and no score")
    return str(severity), best, str(advisory.get("ghsa_id") or source)


def look_up(vuln: dict, api: str) -> tuple[str, float | None, str]:
    """(severity label, highest CVSS score or None, advisory id) for one finding."""
    ids = [vuln["id"], vuln.get("display_id") or "", *vuln["aliases"]]
    ghsa = [i for i in dict.fromkeys(ids) if i.startswith("GHSA-")]
    cves = [i for i in dict.fromkeys(ids) if i.startswith("CVE-")]
    for ghsa_id in ghsa:
        advisory = _get_json(f"{api}/advisories/{urllib.parse.quote(ghsa_id)}")
        if advisory is not None:
            return _rating(advisory, ghsa_id)
    for cve_id in cves:
        found = _get_json(f"{api}/advisories?{urllib.parse.urlencode({'cve_id': cve_id})}")
        if found is None:
            continue
        if not isinstance(found, list):
            raise GateError(f"advisory search for {cve_id} did not return a list")
        if found:
            ratings = [_rating(advisory, cve_id) for advisory in found]
            return max(ratings, key=lambda r: (r[0] == "critical", r[1] or 0.0))
    raise GateError(
        f"no GitHub advisory found for {vuln['id']} (ids tried: {', '.join(ghsa + cves) or 'none'})"
    )


def is_critical(severity: str, score: float | None) -> bool:
    return severity == "critical" or (score is not None and score >= CRITICAL_SCORE)


def run(report_path: str, uv_exit_code: int, api: str) -> int:
    report = load_report(report_path)
    check_exit_code(uv_exit_code, report)
    criticals = 0
    for vuln in report["vulnerabilities"]:
        severity, score, advisory_id = look_up(vuln, api)
        critical = is_critical(severity, score)
        criticals += critical
        dep = vuln["dependency"]
        score_text = "no score" if score is None else f"CVSS {score:g}"
        print(
            f"{'CRITICAL' if critical else 'allowed '}  {dep['name']} {dep['version']}  "
            f"{vuln['id']} -> {advisory_id} ({severity}, {score_text})  {vuln.get('summary') or ''}"
        )
    for status in report["adverse_statuses"]:
        print(f"note      {status.get('name')}: {status.get('status')} {status.get('reason') or ''}")
    total = len(report["vulnerabilities"])
    print(f"{total} finding(s), {criticals} critical.")
    return CRITICAL if criticals else PASS


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("report", help="stdout of `uv audit --locked --output-format json`")
    parser.add_argument("--uv-exit-code", type=int, required=True, help="uv audit's exit code")
    parser.add_argument("--advisory-api", default=DEFAULT_API, help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    try:
        result = run(args.report, args.uv_exit_code, args.advisory_api.rstrip("/"))
    except GateError as exc:
        print(f"AUDIT GATE ERROR (failing closed): {exc}", file=sys.stderr)
        return UNDECIDED
    if result == CRITICAL:
        print("FAIL: critical advisory found.", file=sys.stderr)
    return result


if __name__ == "__main__":
    sys.exit(main())
