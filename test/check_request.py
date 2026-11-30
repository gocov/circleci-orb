#!/usr/bin/env python3
"""Checks what the gocov CLI sent to test/fake_server.py.

    check_request.py <request.json> <token>

The expected values come from the same CircleCI variables the CLI detects
from, so one check serves test/e2e.sh, which sets them by hand, and the
orb's own pipeline (.circleci/test-deploy.yml), where CircleCI does: the
repository, commit, branch and pull request, the link back to the job, and
an uploader naming exactly the CLI release the orb pins.
"""
import json
import os
import re
import sys

path, token = sys.argv[1], sys.argv[2]
env = os.environ.get

root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
with open(os.path.join(root, "src", "commands", "upload.yml")) as f:
    pins = re.findall(r"^ *default: *(v[0-9]+\.[0-9]+\.[0-9]+) *$", f.read(), re.M)
if len(pins) != 1:
    sys.exit(f"FAIL: want one pinned CLI version in src/commands/upload.yml, found {pins}")

with open(path) as f:
    req = json.load(f)
fields = req["fields"]

checks = {
    "authorization": (req["authorization"], "Bearer " + token),
    "repo": (fields.get("repo"), env("CIRCLE_PROJECT_USERNAME", "") + "/" + env("CIRCLE_PROJECT_REPONAME", "")),
    "commit": (fields.get("commit"), env("CIRCLE_SHA1")),
    "ci_provider": (fields.get("ci_provider"), "circleci"),
    "ci_run_url": (fields.get("ci_run_url"), env("CIRCLE_BUILD_URL")),
    "uploader": (fields.get("uploader"), "gocov " + pins[0]),
}
# A tag build has no branch, and only a build with a pull request has one.
if env("CIRCLE_BRANCH"):
    checks["branch"] = (fields.get("branch"), env("CIRCLE_BRANCH"))
if env("CIRCLE_PULL_REQUEST"):
    checks["pr_id"] = (fields.get("pr_id"), env("CIRCLE_PULL_REQUEST").rstrip("/").rsplit("/", 1)[-1])

bad = [f"{k}: got {got!r}, want {want!r}" for k, (got, want) in checks.items() if got != want]
if "example.com/m/a.go" not in fields.get("profile", ""):
    bad.append("profile: the coverage file did not arrive")
if bad:
    sys.exit("FAIL: the upload the CLI sent is not the one expected:\n  " + "\n  ".join(bad))
print("request ok: " + ", ".join(f"{k}={got}" for k, (got, _) in checks.items() if k != "authorization"))
