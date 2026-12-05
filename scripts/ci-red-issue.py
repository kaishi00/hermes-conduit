#!/usr/bin/env python3
"""Keep one GitHub issue open while main's scheduled tests are red.

Neither of main's test runs gates anything: ci.yml's scheduled smoke tests
(every 3 hours) and nightly.yml's full suites. So a failure must not rest on
an email (Eric, 2026-12-05). `.github/workflows/ci-red-issues.yml` runs this
after each of them completes:

- failed: open the run's issue (label `smoke-red` or `nightly-red`) naming the
  run and the merges it tested, or comment on the one already open, so a red
  stretch is one issue, not one per run;
- passed: comment on the open issue with the passing run and close it.

What counts:

- CI: only a run on main started by its cron or dispatched (by the host timer
  or by hand) whose Smoke job ran; a PR's or push's run, or a scheduled run
  that skipped, leaves the issue alone.
- Nightly: only the nightly run (its cron's, or the host timer's dispatch
  titled "Nightly (overnight)"), never a release candidate's. A failure whose
  only lost jobs never got a runner is left to nightly-rerun.yml until its
  last attempt (3), so a short capacity outage opens nothing.

    ci-red-issue.py --run-json run.json --jobs-json jobs.json [--dry-run]

run.json is the workflow_run event's `workflow_run` object, jobs.json the
attempt's jobs list. GitHub calls go through `gh api` (GH_TOKEN and
GITHUB_REPOSITORY from the workflow).
"""

import argparse
import json
import os
import subprocess
import sys
import time

KINDS = {
    "CI": {
        "label": "smoke-red",
        "title": "Scheduled smoke tests are failing on main",
        "what": "The scheduled smoke run",
        "docs": "docs/CI.md, Tests every 3 hours",
    },
    "Nightly": {
        "label": "nightly-red",
        "title": "Nightly tests are failing on main",
        "what": "The nightly run",
        "docs": "docs/CI.md, the nightly workflow",
    },
}
# nightly-rerun.yml reruns a run whose attempt is below this
# (test_ci_red_issue.py ties the two together).
LAST_NIGHTLY_ATTEMPT = 3
# How GitHub words a job stopped at its timeout-minutes; the job itself says
# only "cancelled".
TIMEOUT_TEXT = "exceeded the maximum execution time"
FOOTER = "\n\n---\n_Posted by ci-red-issues.yml (scripts/ci-red-issue.py)._"


def _lost(jobs):
    return [j for j in jobs if j.get("conclusion") not in ("success", "skipped")]


def _unacquired(job):
    return (job.get("conclusion") == "cancelled" and not job.get("runner_id")
            and not job.get("steps"))


def _ran_tests(jobs):
    """Whether any Nightly job but its plan ran (a backup cron that found the
    overnight run skips them all and still passes)."""
    return any(j.get("name", "").lower() != "plan" and j.get("conclusion") not in (None, "skipped")
               for j in jobs)


def tests_passed(name, jobs):
    if name == "CI":
        return any(j.get("name") == "Smoke" and j.get("conclusion") == "success" for j in jobs)
    return _ran_tests(jobs) and not _lost(jobs)


def outcome(run, jobs):
    """'failure', 'success' or None (a run that says nothing about main's tests)."""
    name = run.get("name")
    if run.get("head_branch") != "main" or name not in KINDS:
        return None
    event = run.get("event")
    conclusion = run.get("conclusion")
    if name == "CI":
        if event not in ("schedule", "workflow_dispatch"):
            return None
        # Smoke's own result: the run's can be cancelled after Smoke passed.
        # A Smoke stopped at its timeout reads "timed_out" (mark_timeouts).
        smoke = next((j.get("conclusion") for j in jobs if j.get("name") == "Smoke"), None)
        if smoke == "success":
            return "success"
        if smoke in ("failure", "timed_out"):
            return "failure"
        return None
    if not (event == "schedule" or run.get("display_title") == "Nightly (overnight)"):
        return None
    if conclusion == "success":
        return "success" if _ran_tests(jobs) else None
    if conclusion != "failure":
        return None
    lost = _lost(jobs)
    if lost and all(_unacquired(j) for j in lost) and (run.get("run_attempt") or 1) < LAST_NIGHTLY_ATTEMPT:
        return None  # nightly-rerun.yml reruns it
    return "failure"


def plan_action(result, open_issue):
    """'open', 'comment', 'close' or None."""
    if result == "failure":
        return "comment" if open_issue else "open"
    if result == "success":
        return "close" if open_issue else None
    return None


def failed_jobs_text(jobs):
    lost = _lost(jobs)
    if not lost:
        return ""
    return "\n\nJobs that didn't pass: " + ", ".join(
        "{0} ({1})".format(j.get("name"), j.get("conclusion")) for j in lost) + "."


def merges_text(log_lines, limit=30):
    lines = [l.strip() for l in log_lines if l.strip()]
    if not lines:
        return ""
    shown = ["- " + l for l in lines[:limit]]
    if len(lines) > limit:
        shown.append("- ... and {0} more".format(len(lines) - limit))
    return "\n\nMerges since the last run that passed:\n\n" + "\n".join(shown)


def failure_body(kind, run, jobs, log_lines):
    k = KINDS[kind]
    return (
        "{what} failed at `{head}`: {url}{jobs}{merges}\n\n"
        "Whoever merged the break fixes main forward ({docs}). This issue "
        "closes itself when a later run passes."
    ).format(what=k["what"], head=(run.get("head_sha") or "")[:12],
             url=run.get("html_url"), jobs=failed_jobs_text(jobs),
             merges=merges_text(log_lines), docs=k["docs"]) + FOOTER


def success_body(run):
    return "Passed again at `{0}`: {1}. Closing.".format(
        (run.get("head_sha") or "")[:12], run.get("html_url")) + FOOTER


def _writes(args, payload):
    """True unless the call is a GET (`gh api` sends a POST when given a body)."""
    for i, a in enumerate(args[:-1]):
        if a == "-X":
            return args[i + 1] != "GET"
    return payload is not None


def gh(args, payload=None, tries=None):
    """`gh api`, tried up to `tries` times: the report runs once per run, so
    a GitHub hiccup must not lose it (the next scheduled run skips a tested
    head and says nothing). Only reads are retried by default: a POST GitHub
    applied whose answer was lost would be made twice."""
    if tries is None:
        tries = 1 if _writes(args, payload) else 3
    cmd = ["gh", "api"] + args
    if payload is not None:
        cmd += ["--input", "-"]
    for attempt in range(tries):
        try:
            out = subprocess.run(cmd, input=json.dumps(payload) if payload is not None else None,
                                 capture_output=True, text=True, check=True)
            return json.loads(out.stdout) if out.stdout.strip() else None
        except subprocess.CalledProcessError as e:
            if attempt + 1 >= tries:
                sys.stderr.write(e.stderr or "")
                raise
            time.sleep(10 * (attempt + 1))


def mark_timeouts(repo, jobs, fetch=None):
    """Mark a cancelled Smoke that ran and hit its timeout-minutes as
    "timed_out": GitHub reports such a job as cancelled, and only its
    annotation tells it from one cancelled by hand."""
    fetch = fetch or (lambda args: gh(args))
    for j in jobs:
        if j.get("name") != "Smoke" or j.get("conclusion") != "cancelled" or _unacquired(j):
            continue
        try:
            notes = fetch(["repos/{0}/check-runs/{1}/annotations".format(repo, j.get("id"))]) or []
        except subprocess.CalledProcessError:
            print("::warning::Couldn't read the cancelled Smoke job's annotations; "
                  "treating it as cancelled, not timed out")
            continue
        if any(TIMEOUT_TEXT in (n.get("message") or "") for n in notes):
            j["conclusion"] = "timed_out"
    return jobs


def last_passing_sha(repo, run):
    """Head of the newest run of the same kind created before this one whose
    tests ran and passed, or ''."""
    events = ("schedule", "workflow_dispatch")
    best = ("", "")
    for ev in events:
        try:
            runs = gh(["-X", "GET", "repos/{0}/actions/workflows/{1}/runs".format(repo, run["workflow_id"]),
                       "-f", "branch=main", "-f", "event=" + ev, "-f", "status=completed",
                       "-f", "per_page=50"]) or {}
        except subprocess.CalledProcessError:
            continue
        for r in runs.get("workflow_runs", []):
            # Judged by its test jobs, not its conclusion: CI's can be
            # cancelled after Smoke passed, and a skipped run passes.
            if r.get("id") == run.get("id") or r.get("created_at", "") >= run.get("created_at", ""):
                continue
            if run.get("name") == "Nightly" and not (
                    r.get("event") == "schedule" or r.get("display_title") == "Nightly (overnight)"):
                continue
            try:
                jobs = (gh(["repos/{0}/actions/runs/{1}/jobs?per_page=100".format(repo, r["id"])]) or {}).get("jobs", [])
            except subprocess.CalledProcessError:
                continue
            if not tests_passed(run.get("name"), jobs):
                continue
            if r.get("created_at", "") > best[0]:
                best = (r.get("created_at", ""), r.get("head_sha", ""))
            break
    return best[1]


def git_log(since, head):
    if not since or not head:
        return []
    try:
        out = subprocess.run(["git", "log", "--first-parent", "--oneline",
                              "{0}..{1}".format(since, head)],
                             capture_output=True, text=True, check=True)
        return out.stdout.splitlines()
    except (OSError, subprocess.CalledProcessError):
        return []


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--run-json", required=True)
    p.add_argument("--jobs-json", required=True)
    p.add_argument("--dry-run", action="store_true")
    args = p.parse_args(argv)
    with open(args.run_json) as f:
        run = json.load(f)
    with open(args.jobs_json) as f:
        jobs = json.load(f)
    if isinstance(jobs, dict):
        jobs = jobs.get("jobs", [])

    repo = os.environ.get("GITHUB_REPOSITORY", "")
    if run.get("name") == "CI" and repo:
        mark_timeouts(repo, jobs)  # read-only, so a dry run does it too
    result = outcome(run, jobs)
    if result is None:
        print("{0} run {1}: says nothing about main's tests".format(run.get("name"), run.get("id")))
        return 0
    kind = run["name"]
    label = KINDS[kind]["label"]

    def open_issues():
        found = gh(["-X", "GET", "repos/{0}/issues".format(repo), "-f", "labels=" + label,
                    "-f", "state=open", "-f", "per_page=100"]) or []
        return [i["number"] for i in found if "pull_request" not in i]

    issues = [] if args.dry_run else open_issues()
    open_issue = issues[0] if issues else None

    action = plan_action(result, open_issue)
    print("{0} {1}, open issue {2}: {3}".format(kind, result, open_issue, action or "nothing to do"))
    if action is None or args.dry_run:
        return 0

    if action == "close":
        # Every open one: a create retried by hand can leave two. One that
        # fails doesn't keep the rest open; the run still fails after.
        failed = []
        for number in issues:
            try:
                gh(["-X", "POST", "repos/{0}/issues/{1}/comments".format(repo, number)],
                   {"body": success_body(run)})
            except Exception as error:  # noqa: BLE001 - the close still goes
                print("couldn't comment on #{0}: {1}".format(number, error), file=sys.stderr)
                failed.append(number)
            try:
                gh(["-X", "PATCH", "repos/{0}/issues/{1}".format(repo, number)],
                   {"state": "closed", "state_reason": "completed"}, tries=3)
            except Exception as error:  # noqa: BLE001 - reported below
                print("couldn't close #{0}: {1}".format(number, error), file=sys.stderr)
                if number not in failed:
                    failed.append(number)
                continue
            print("closed #{0}".format(number))
        if failed:
            raise RuntimeError("couldn't comment on or close " + ", ".join("#{0}".format(n) for n in failed))
        return 0

    body = failure_body(kind, run, jobs, git_log(last_passing_sha(repo, run), run.get("head_sha")))
    if action == "comment":
        gh(["-X", "POST", "repos/{0}/issues/{1}/comments".format(repo, open_issue)], {"body": body})
        print("::warning::{0} still failing: issue #{1}".format(KINDS[kind]["what"], open_issue))
        return 0
    try:
        gh(["-X", "POST", "repos/{0}/labels".format(repo)],
           {"name": label, "color": "d73a4a", "description": KINDS[kind]["title"]}, tries=1)
    except subprocess.CalledProcessError:
        pass  # already there
    try:
        number = gh(["-X", "POST", "repos/{0}/issues".format(repo)],
                    {"title": KINDS[kind]["title"], "body": body, "labels": [label]})["number"]
    except subprocess.CalledProcessError:
        # The create may have landed with its answer lost: look before
        # failing, rather than post it again.
        time.sleep(10)
        found = open_issues()
        if not found:
            raise
        number = found[0]
    print("::warning::{0} failed: issue #{1}".format(KINDS[kind]["what"], number))
    return 0


if __name__ == "__main__":
    sys.exit(main())
