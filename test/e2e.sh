#!/usr/bin/env bash
# End-to-end test for the orb's upload script with the CLI it pins:
#   bash test/e2e.sh
# Runs src/scripts/upload.sh the way the `upload` command's step does, with
# the variables the command sets and the ones CircleCI gives a job: the
# pinned release is downloaded and checksum-verified, and a real profile is
# uploaded to test/fake_server.py. test/check_request.py then checks what
# arrived: the token, what the CLI detected from the CircleCI variables,
# and an uploader naming exactly the release the orb pins. The server
# answers that the commit failed its gate, which the step only reports; run
# again with fail_on_gate, it must exit 3. Then two files in one step: a CLI
# from v0.42.0 on sends them as one request (both under `profiles`), an
# older one sends one request per file and the step warns that only the
# last counts; the expectations follow the pinned version, so the test
# holds on either side of a bump. Then two JUnit reports beside the
# coverage (test_results): a CLI with `gocov upload-tests` sends them after
# the coverage, as a request of their own that check_request.py checks
# like the coverage's, still sends them when the gate fails and the step
# exits 3, and a server refusing them only makes the step warn; a CLI from
# before the command sends none, and the step warns and passes. Last, a
# build of a pull request from a fork, which has no token, must upload
# nothing and pass.
#
# By default the script runs under this machine's sh. Three variables change
# that:
#   GOCOV_E2E_IMAGE=alpine:3.22   run it in that image, as a docker executor
#                                 would (needs docker; busybox sh, wget)
#   GOCOV_E2E_RELEASE_DIR=<dir>   serve the release from <dir> (the binaries
#                                 and their checksums.txt) through
#                                 test/stub_curl.sh instead of downloading
#                                 it, to test against a CLI that is not
#                                 released yet
#   GOCOV_E2E_VERSION=vX.Y.Z      the version parameter, and the version the
#                                 CLI must report, instead of the pin in
#                                 src/commands/upload.yml: give it with a
#                                 release dir whose CLI is another version
#                                 (a release dir's binaries are served
#                                 whatever version is asked for)
# The orb's own pipeline (.circleci/test-deploy.yml) remains the test of the
# packed orb on CircleCI itself.
set -euo pipefail

cd "$(dirname "$0")/.."
root=$PWD
dir=$(mktemp -d "$PWD/e2e-scratch.XXXXXX")
server=
# wait, so that bash does not report the server's end; its status is the
# signal's, hence the || true.
trap '[ -z "$server" ] || { kill "$server"; wait "$server" || true; } 2>/dev/null; rm -rf "$dir"' EXIT
chmod 777 "$dir"

pin=$(sed -n 's/^ *default: *\(v[0-9]*\.[0-9]*\.[0-9]*\) *$/\1/p' src/commands/upload.yml)
[ -n "$pin" ] || { echo "FAIL: no pinned CLI version in src/commands/upload.yml"; exit 1; }
want=${GOCOV_E2E_VERSION:-$pin}
image=${GOCOV_E2E_IMAGE:-}
release=${GOCOV_E2E_RELEASE_DIR:-}

port=${GOCOV_E2E_PORT:-18766}
python3 test/fake_server.py "$port" "$dir" &
server=$!
for _ in $(seq 1 50); do
  (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break
  sleep 0.1
done

printf 'mode: atomic\nexample.com/m/a.go:1.1,3.2 1 1\n' >"$dir/coverage.out"

# What CircleCI gives a job building a pull request of the project's own.
circle=(
  CIRCLECI=true
  CIRCLE_SHA1=0123456789abcdef0123456789abcdef01234567
  CIRCLE_BRANCH=feature
  CIRCLE_PROJECT_USERNAME=gocov
  CIRCLE_PROJECT_REPONAME=e2e
  CIRCLE_REPOSITORY_URL=git@github.com:gocov/e2e.git
  CIRCLE_PULL_REQUEST=https://github.com/gocov/e2e/pull/42
  CIRCLE_BUILD_URL=https://circleci.com/gh/gocov/e2e/7
)

# step <exit status> <fail_on_gate> [VAR=value ...]: run the script as the
# command's step would, with the parameters at their defaults but for the
# server and fail_on_gate (1 or 0, as CircleCI renders a boolean), and any
# further variables given. It must exit with that status. The output is
# left in $out.
out=
step() {
  local status=$1 gate=$2 rc=0
  shift 2
  local vars=(
    GOCOV_ORB_FILES=coverage.out GOCOV_ORB_TOKEN_VAR=GOCOV_TOKEN GOCOV_ORB_PART=
    GOCOV_ORB_IGNORE= "GOCOV_ORB_SERVER=http://127.0.0.1:$port"
    GOCOV_ORB_FAIL_ON_ERROR=1 "GOCOV_ORB_FAIL_ON_GATE=$gate" "GOCOV_ORB_VERSION=$want"
    GOCOV_TOKEN=e2e-token "${circle[@]}" "$@"
  )
  if [ -n "$image" ]; then
    local args=() v
    for v in "${vars[@]}"; do args+=(-e "$v"); done
    if [ -n "$release" ]; then
      args+=(-e FAKE_RELEASE_DIR=/release -e FAKE_CURL_LOG=/work/curl.log
        -e PATH=/stub:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        -v "$release":/release:ro -v "$root/test/stub_curl.sh":/stub/curl:ro)
    fi
    out=$(docker run --rm --network host "${args[@]}" \
      -v "$dir":/work -v "$root/src/scripts/upload.sh":/upload.sh:ro \
      -w /work "$image" sh /upload.sh 2>&1) || rc=$?
  else
    # env -i: nothing of this machine's environment, or of the CI job this
    # test may itself be running in, reaches the script or the CLI.
    local path=$PATH
    if [ -n "$release" ]; then
      mkdir -p "$dir/stub"
      cp test/stub_curl.sh "$dir/stub/curl" && chmod +x "$dir/stub/curl"
      path="$dir/stub:$PATH"
      vars+=("FAKE_RELEASE_DIR=$release" "FAKE_CURL_LOG=$dir/curl.log")
    fi
    out=$(cd "$dir" && env -i PATH="$path" HOME="$HOME" "${vars[@]}" sh "$root/src/scripts/upload.sh" 2>&1) || rc=$?
  fi
  printf '%s\n' "$out"
  [ "$rc" -eq "$status" ] || { echo "FAIL: the script exited $rc, want $status"; exit 1; }
}

# says <line>...: each line must be in the last step's output.
says() {
  local line
  for line in "$@"; do
    grep -qF -- "$line" <<<"$out" || { echo "FAIL: the output has no '$line'"; exit 1; }
  done
}

echo "--- upload: the failed gate is reported, and the step passes"
step 0 0
says "gocov $want" 'uploaded: 75.0% (3/4 statements)' \
  'gate: failed: total coverage 75% is below the minimum 90%'
env "${circle[@]}" python3 test/check_request.py "$dir/request.json" e2e-token "$want"

echo "--- the same upload with fail_on_gate: the step exits 3"
step 3 1
says 'gate: failed: total coverage 75% is below the minimum 90%' 'coverage gate failed'

# The CLI takes several files in one upload from v0.42.0 on.
IFS=. read -r major minor _ <<<"${want#v}"
if [ "$major" -gt 0 ] || [ "$minor" -ge 42 ]; then
  echo "--- two files in one step: $want sends them as one upload"
else
  echo "--- two files in one step: $want sends one upload per file, and the step warns"
fi
rm -f "$dir/requests.jsonl"
printf 'mode: atomic\nexample.com/m/b.go:1.1,2.2 1 0\n' >"$dir/second.out"
step 0 0 GOCOV_ORB_FILES=coverage.out,second.out
requests=$(grep -c . "$dir/requests.jsonl")
if [ "$major" -gt 0 ] || [ "$minor" -ge 42 ]; then
  says 'uploading 2 files as one report: coverage.out second.out' \
    'merged 2 files into one report' 'uploaded 2 file(s)'
  ! grep -qF 'warning' <<<"$out" || { echo "FAIL: a warning, with a CLI that takes several files"; exit 1; }
  [ "$requests" -eq 1 ] || { echo "FAIL: $requests requests, want 1"; exit 1; }
  python3 -c '
import json, sys
fields = json.load(open(sys.argv[1]))["fields"]
got = fields.get("profiles", [])
if "profile" in fields or len(got) != 2 or "a.go" not in got[0] or "b.go" not in got[1]:
    sys.exit("FAIL: want both files, in order, under profiles; got " + json.dumps(fields))
' "$dir/request.json"
  env "${circle[@]}" python3 test/check_request.py "$dir/request.json" e2e-token "$want"
else
  says "warning: gocov CLI $want uploads one file at a time" \
    'gocov: uploading coverage.out' 'gocov: uploading second.out' 'uploaded 2 file(s)'
  [ "$requests" -eq 2 ] || { echo "FAIL: $requests requests, want 2"; exit 1; }
fi

# Two JUnit reports: three test cases between them, one failed, one skipped.
mkdir -p "$dir/junit"
printf '<testsuite name="unit"><testcase name="a"/><testcase name="b"><failure/></testcase></testsuite>\n' >"$dir/junit/unit.xml"
printf '<testsuite name="e2e"><testcase name="c"><skipped/></testcase></testsuite>\n' >"$dir/junit/e2e.xml"
# test_count: how many test-results requests the server has recorded.
test_count() { if [ -e "$dir/test-results.jsonl" ]; then grep -c . "$dir/test-results.jsonl"; else echo 0; fi; }

# Whether the CLI has upload-tests is read from the step's own output: the
# tests below follow it, so the test holds on either side of the bump to a
# CLI that has the command. The final line says which side it was.
echo "--- test results beside the coverage: one request of their own, or a warning from a CLI without upload-tests"
rm -f "$dir/request.json" "$dir/test-results.json" "$dir/test-results.jsonl"
step 0 0 GOCOV_ORB_TEST_RESULTS='junit/*.xml'
says 'uploaded: 75.0% (3/4 statements)'
env "${circle[@]}" python3 test/check_request.py "$dir/request.json" e2e-token "$want"
if grep -qF 'has no upload-tests command' <<<"$out"; then
  tests=0
  says "warning: gocov CLI $want has no upload-tests command, so the test results were not uploaded"
  [ "$(test_count)" -eq 0 ] || { echo "FAIL: test results arrived all the same"; exit 1; }
else
  tests=1
  says 'uploading test results: junit/e2e.xml junit/unit.xml' \
    'uploaded test results for 0123456: 3 cases (1 failed, 1 skipped)'
  [ "$(test_count)" -eq 1 ] || { echo "FAIL: $(test_count) test-results requests, want 1"; exit 1; }
  env "${circle[@]}" python3 test/check_request.py --test-results "$dir/test-results.json" e2e-token "$want"
  python3 -c '
import json, sys
got = json.load(open(sys.argv[1]))["fields"].get("reports", [])
if len(got) != 2 or "\"e2e\"" not in got[0] or "\"unit\"" not in got[1]:
    sys.exit("FAIL: want both reports, in order, under reports; got " + json.dumps(got))
' "$dir/test-results.json"
fi

echo "--- test results with fail_on_gate: the step still exits 3"
rm -f "$dir/test-results.jsonl"
step 3 1 GOCOV_ORB_TEST_RESULTS='junit/*.xml'
says 'coverage gate failed'
if [ "$tests" -eq 1 ]; then
  says 'uploaded test results for 0123456'
  [ "$(test_count)" -eq 1 ] || { echo "FAIL: no test results after the failed gate"; exit 1; }
else
  says 'has no upload-tests command'
fi

if [ "$tests" -eq 1 ]; then
  echo "--- the server refuses the test results: the step warns, and passes"
  echo 422 >"$dir/test-results-status"
  step 0 0 GOCOV_ORB_TEST_RESULTS='junit/*.xml'
  rm -f "$dir/test-results-status"
  says 'uploaded: 75.0% (3/4 statements)' 'the fake server refuses these test results' \
    'warning: the test-results upload failed (see above); test results never fail the step'
fi

echo "--- a pull request from a fork, with no token: nothing is uploaded, and the step passes"
rm -f "$dir/request.json" "$dir/curl.log" "$dir/test-results.jsonl"
step 0 1 GOCOV_TOKEN= CIRCLE_PR_NUMBER=42 GOCOV_ORB_TEST_RESULTS='junit/*.xml'
says 'Skipping the coverage upload'
[ ! -e "$dir/request.json" ] || { echo "FAIL: the fork's build uploaded all the same"; exit 1; }
[ "$(test_count)" -eq 0 ] || { echo "FAIL: the fork's build uploaded test results all the same"; exit 1; }
[ ! -e "$dir/curl.log" ] || { echo "FAIL: the fork's build downloaded the CLI all the same"; exit 1; }

if [ "$tests" -eq 1 ]; then
  tests_said="test results go up after the coverage, after a failed gate too, and a refusal only warns"
else
  tests_said="test results are skipped with a warning, as $want has no upload-tests"
fi
echo "e2e passed: $want uploaded through the orb's script${image:+ in $image}${release:+, served from $release}; a failed gate fails the step only with fail_on_gate, two files go up as $want takes them, $tests_said, and a fork's build without a token skips the upload"
