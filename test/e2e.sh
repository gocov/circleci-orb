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
# again with fail_on_gate, it must exit 3. Last, a build of a pull request
# from a fork, which has no token, must upload nothing and pass.
#
# By default the script runs under this machine's sh. Two variables change
# that:
#   GOCOV_E2E_IMAGE=alpine:3.22   run it in that image, as a docker executor
#                                 would (needs docker; busybox sh, wget)
#   GOCOV_E2E_RELEASE_DIR=<dir>   serve the release from <dir> (the binaries
#                                 and their checksums.txt) through
#                                 test/stub_curl.sh instead of downloading
#                                 it, to test against a CLI that is not
#                                 released yet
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

want=$(sed -n 's/^ *default: *\(v[0-9]*\.[0-9]*\.[0-9]*\) *$/\1/p' src/commands/upload.yml)
[ -n "$want" ] || { echo "FAIL: no pinned CLI version in src/commands/upload.yml"; exit 1; }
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
env "${circle[@]}" python3 test/check_request.py "$dir/request.json" e2e-token

echo "--- the same upload with fail_on_gate: the step exits 3"
step 3 1
says 'gate: failed: total coverage 75% is below the minimum 90%' 'coverage gate failed'

echo "--- a pull request from a fork, with no token: nothing is uploaded, and the step passes"
rm -f "$dir/request.json" "$dir/curl.log"
step 0 1 GOCOV_TOKEN= CIRCLE_PR_NUMBER=42
says 'Skipping the coverage upload'
[ ! -e "$dir/request.json" ] || { echo "FAIL: the fork's build uploaded all the same"; exit 1; }
[ ! -e "$dir/curl.log" ] || { echo "FAIL: the fork's build downloaded the CLI all the same"; exit 1; }

echo "e2e passed: $want uploaded through the orb's script${image:+ in $image}${release:+, served from $release}; a failed gate fails the step only with fail_on_gate, and a fork's build without a token skips the upload"
