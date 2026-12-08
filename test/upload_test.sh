#!/usr/bin/env bash
# Unit tests for src/scripts/upload.sh: the token, fork, file, checksum,
# gate and test-results logic, with no network. test/stub_curl.sh stands in for curl and
# serves a fake release whose "CLI" is a shell script that records how it
# was called and exits with the code the case asked for. Every case runs
# the script under both sh and bash, the two shells CircleCI runs a step
# with. Run: bash test/upload_test.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
SCRIPT="$PWD/src/scripts/upload.sh"
COMMAND="$PWD/src/commands/upload.yml"

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
bin="$scratch/bin" release="$scratch/release" work="$scratch/work"
mkdir -p "$bin" "$release" "$work/cover" "$work/my dir" "$work/cover/sub.out" "$work/junit/dir.xml"
cp test/stub_curl.sh "$bin/curl"
chmod +x "$bin/curl"
# The script waits between download attempts; here the wait is only noted.
cat >"$bin/sleep" <<'SLEEP'
#!/bin/sh
echo "SLEPT $1"
SLEEP
chmod +x "$bin/sleep"

# The fake CLI answers `version` with "gocov $FAKE_GOCOV_VERSION" (a case
# picks the CLI generation that way; unset, "gocov fake" parses as no
# release and counts as new). An upload prints the token, server, part and
# ignore list it saw in the environment and its arguments, then exits with
# $FAKE_GOCOV_EXIT_<file> for its last file (a.out reads
# FAKE_GOCOV_EXIT_a_out), else $FAKE_GOCOV_EXIT, so a multi-file case can
# fail one upload and not the other. `upload-tests -h` is how the script
# asks whether the CLI has that command, with the output thrown away, so
# the fake notes it in $FAKE_GOCOV_PROBES and exits 0, or 1 as v0.44.0 and
# older do when a case sets FAKE_GOCOV_NO_TESTS. An `upload-tests` call
# prints a line of its own, GOCOV_TESTS_CALLED (calls counts only the
# coverage uploads), and exits with $FAKE_GOCOV_TESTS_EXIT.
cat >"$scratch/gocov" <<'FAKE'
#!/bin/sh
if [ "$1" = version ]; then echo "gocov ${FAKE_GOCOV_VERSION:-fake}"; exit 0; fi
if [ "$1" = upload-tests ]; then
  [ "${2:-}" != -h ] || echo probe >>"$FAKE_GOCOV_PROBES"
  if [ -n "${FAKE_GOCOV_NO_TESTS:-}" ]; then echo "usage: gocov upload [flags] <coverage file>..." >&2; exit 1; fi
  [ "${2:-}" != -h ] || exit 0
  shift
  echo "GOCOV_TESTS_CALLED token=${GOCOV_TOKEN:-<none>} server=${GOCOV_SERVER:-<none>} part=${GOCOV_PART:-<none>} args=$*"
  exit "${FAKE_GOCOV_TESTS_EXIT:-0}"
fi
for last in "$@"; do :; done
echo "GOCOV_CALLED token=${GOCOV_TOKEN:-<none>} server=${GOCOV_SERVER:-<none>} part=${GOCOV_PART:-<none>} ignore=${GOCOV_IGNORE:-<none>} args=$*"
key=$(printf '%s' "$last" | tr -c 'A-Za-z0-9' '_')
eval "code=\${FAKE_GOCOV_EXIT_$key:-\${FAKE_GOCOV_EXIT:-0}}"
exit "$code"
FAKE
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
assets="gocov-linux-amd64 gocov-linux-arm64 gocov-darwin-amd64 gocov-darwin-arm64"
for a in $assets; do cp "$scratch/gocov" "$release/$a"; done
# shellcheck disable=SC2086 # the asset names, split on purpose
(cd "$release" && sha256 $assets >checksums.txt)

# A release whose binaries are not the ones its checksums.txt lists, one
# whose checksums.txt lists none of them, and one that does not exist.
tampered="$scratch/tampered" unlisted="$scratch/unlisted" missing="$scratch/missing"
mkdir -p "$tampered" "$unlisted" "$missing"
cp "$release"/* "$tampered/" && cp "$release"/* "$unlisted/"
for a in $assets; do echo "# tampered" >>"$tampered/$a"; done
echo "0000  something-else" >"$unlisted/checksums.txt"

# A uname for an architecture gocov publishes no CLI for.
riscv="$scratch/riscv"
mkdir -p "$riscv"
cat >"$riscv/uname" <<'UNAME'
#!/bin/sh
if [ "$1" = -m ]; then echo riscv64; else echo Linux; fi
UNAME
chmod +x "$riscv/uname"

for f in cov.out a.out b.out cover/x.out cover/y.out "my dir/c.out"; do
  printf 'mode: atomic\n' >"$work/$f"
done
for f in junit/unit.xml junit/e2e.xml "my dir/t.xml"; do
  printf '<testsuite><testcase name="t"/></testsuite>\n' >"$work/$f"
done

fails=0
OUT=""
SH="sh"
EXTRA_PATH=""

# reset clears everything the script reads, then sets the variables the
# command always provides, at its defaults, as CircleCI renders them: a
# boolean arrives as 1 or 0. Each case sets the rest before calling run.
reset() {
  unset GOCOV_TOKEN MY_TOKEN GOCOV_SERVER GOCOV_PART GOCOV_IGNORE CIRCLE_PR_NUMBER \
    FAKE_GOCOV_EXIT FAKE_GOCOV_EXIT_a_out FAKE_GOCOV_EXIT_b_out FAKE_GOCOV_VERSION \
    FAKE_CURL_FAILS FAKE_GOCOV_NO_TESTS FAKE_GOCOV_TESTS_EXIT
  export GOCOV_ORB_FILES=cov.out GOCOV_ORB_TEST_RESULTS='' GOCOV_ORB_TOKEN_VAR=GOCOV_TOKEN \
    GOCOV_ORB_PART='' GOCOV_ORB_IGNORE='' GOCOV_ORB_SERVER='' GOCOV_ORB_FAIL_ON_ERROR=1 \
    GOCOV_ORB_FAIL_ON_GATE=0 GOCOV_ORB_VERSION=v9.9.9
  export FAKE_RELEASE_DIR="$release" FAKE_CURL_LOG="$scratch/curl.log" \
    FAKE_GOCOV_PROBES="$scratch/probes.log"
  EXTRA_PATH=""
  : >"$FAKE_CURL_LOG"
  : >"$FAKE_GOCOV_PROBES"
}

run() { # run <expected-exit> <description>
  local want=$1 desc=$2 rc
  OUT=$(cd "$work" && PATH="${EXTRA_PATH:+$EXTRA_PATH:}$bin:$PATH" "$SH" "$SCRIPT" 2>&1)
  rc=$?
  if [ "$rc" != "$want" ]; then
    echo "FAIL [$SH]: $desc: exit $rc, want $want"
    printf '%s\n' "$OUT" | sed 's/^/    /'
    fails=$((fails + 1))
  else
    echo "ok [$SH]: $desc"
  fi
}

has() { grep -qF -- "$1" <<<"$OUT" || { echo "  FAIL: output missing '$1'"; fails=$((fails + 1)); }; }
lacks() { ! grep -qF -- "$1" <<<"$OUT" || { echo "  FAIL: output should not contain '$1'"; fails=$((fails + 1)); }; }
calls() { # calls <count>: how many times the script ran `gocov upload`
  local n
  n=$(grep -c '^GOCOV_CALLED' <<<"$OUT" || true)
  [ "$n" = "$1" ] || { echo "  FAIL: $n upload call(s), want $1"; fails=$((fails + 1)); }
}
downloads() { # downloads <count>: how many URLs the script asked curl for
  local n
  n=$(grep -c . "$FAKE_CURL_LOG" || true)
  [ "$n" = "$1" ] || { echo "  FAIL: $n download(s), want $1"; fails=$((fails + 1)); }
}
test_calls() { # test_calls <count>: how many times the script ran `gocov upload-tests`
  local n
  n=$(grep -c '^GOCOV_TESTS_CALLED' <<<"$OUT" || true)
  [ "$n" = "$1" ] || { echo "  FAIL: $n upload-tests call(s), want $1"; fails=$((fails + 1)); }
}
probes() { # probes <count>: how many times the script asked the CLI whether it has upload-tests
  local n
  n=$(grep -c . "$FAKE_GOCOV_PROBES" || true)
  [ "$n" = "$1" ] || { echo "  FAIL: $n upload-tests probe(s), want $1"; fails=$((fails + 1)); }
}
before() { # before <first> <second>: a line with <first> comes before any with <second>
  local a b
  a=$(grep -nF -- "$1" <<<"$OUT" | head -1 | cut -d: -f1)
  b=$(grep -nF -- "$2" <<<"$OUT" | head -1 | cut -d: -f1)
  if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then
    echo "  FAIL: '$1' does not come before '$2'"
    fails=$((fails + 1))
  fi
}

# The command hands the script its parameters under GOCOV_ORB_* names; the
# two files must agree on them. And the script must stay free of "<<":
# packed into the orb, CircleCI reads that as the start of a parameter.
in_command=$(grep -o 'GOCOV_ORB_[A-Z_]*' "$COMMAND" | sort -u)
in_script=$(grep -o 'GOCOV_ORB_[A-Z_]*' "$SCRIPT" | sort -u)
if [ "$in_command" = "$in_script" ]; then
  echo "ok: the command and the script agree on the GOCOV_ORB_* variables"
else
  echo "FAIL: the command sets and the script reads different GOCOV_ORB_* variables:"
  diff <(echo "$in_command") <(echo "$in_script") | sed 's/^/    /'
  fails=$((fails + 1))
fi
if grep -n '<<' "$SCRIPT"; then
  echo "FAIL: src/scripts/upload.sh contains '<<' (see above)"
  fails=$((fails + 1))
else
  echo "ok: no '<<' in the script"
fi

cases() {
  # --- the token
  reset
  export GOCOV_TOKEN=secret
  run 0 "token upload succeeds"
  has "GOCOV_CALLED token=secret server=<none> part=<none> ignore=<none> args=upload cov.out"
  has "uploaded 1 file(s)"
  downloads 2
  # Nothing but the pinned release is asked for.
  if grep -qv '^https://github.com/gocov/gocov/releases/download/v9\.9\.9/' "$FAKE_CURL_LOG"; then
    echo "  FAIL: downloaded from somewhere other than the pinned release:"
    sed 's/^/    /' "$FAKE_CURL_LOG"
    fails=$((fails + 1))
  fi

  reset
  export MY_TOKEN=other GOCOV_TOKEN=stale GOCOV_ORB_TOKEN_VAR=MY_TOKEN
  run 0 "the token is read from the variable the parameter names"
  has "GOCOV_CALLED token=other"

  # A value that is no variable name may be a pasted token: refuse it
  # without echoing it.
  reset
  export GOCOV_ORB_TOKEN_VAR='s3cr3t-value'
  run 1 "a token parameter that is not a variable name fails"
  has "takes the name of an environment variable"
  lacks "s3cr3t-value"
  downloads 0

  reset
  run 1 "no token on the project's own build fails"
  has "no upload token: \$GOCOV_TOKEN is empty"
  lacks "GOCOV_CALLED"
  downloads 0

  reset
  export GOCOV_ORB_FAIL_ON_ERROR=0
  run 0 "no token warns when fail_on_error is false"
  has "warning: no upload token"
  lacks "GOCOV_CALLED"

  # --- pull requests from forks: no token, no upload, never a failure
  reset
  export CIRCLE_PR_NUMBER=42
  run 0 "a fork's build without a token skips the upload"
  has "Skipping the coverage upload"
  lacks "GOCOV_CALLED"
  lacks "warning"
  lacks "error"
  downloads 0

  reset
  export CIRCLE_PR_NUMBER=42 GOCOV_ORB_FAIL_ON_GATE=1
  run 0 "a fork's build without a token skips under fail_on_gate too"
  has "Skipping the coverage upload"
  downloads 0

  reset
  export CIRCLE_PR_NUMBER=42 GOCOV_TOKEN=secret
  run 0 "a fork's build that was given the token uploads"
  has "GOCOV_CALLED token=secret"

  # --- server, part and ignore
  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_SERVER=https://gocov.example GOCOV_ORB_PART=backend \
    GOCOV_ORB_IGNORE='cmd/preview/**,*_mock.go'
  run 0 "server, part and ignore reach the CLI through its environment"
  has "server=https://gocov.example part=backend ignore=cmd/preview/**,*_mock.go args=upload cov.out"

  reset
  export GOCOV_TOKEN=secret GOCOV_SERVER=https://ctx.example GOCOV_PART=jobpart GOCOV_IGNORE='gen/**'
  run 0 "empty parameters leave the job's own GOCOV_* variables alone"
  has "server=https://ctx.example part=jobpart ignore=gen/** args=upload cov.out"

  reset
  export GOCOV_TOKEN=secret GOCOV_SERVER=https://ctx.example GOCOV_ORB_SERVER=https://param.example
  run 0 "a parameter wins over the job's variable"
  has "server=https://param.example"

  # --- a failed upload
  reset
  export GOCOV_TOKEN=secret FAKE_GOCOV_EXIT=1
  run 1 "a failed upload fails the step"
  has "error: 1 of 1 upload(s) failed"

  reset
  export GOCOV_TOKEN=secret FAKE_GOCOV_EXIT=1 GOCOV_ORB_FAIL_ON_ERROR=0
  run 0 "a failed upload warns when fail_on_error is false"
  has "warning: 1 of 1 upload(s) failed"

  reset
  export GOCOV_TOKEN=secret FAKE_GOCOV_EXIT=1 GOCOV_ORB_FAIL_ON_ERROR=false
  run 0 "fail_on_error is read as a word too"
  has "warning: 1 of 1 upload(s) failed"

  # --- the files
  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES='a.out, cover/*.out ,my dir/c.out' FAKE_GOCOV_VERSION=v0.42.0
  run 0 "comma-separated globs, trimmed, with a space in a path, sent as one upload"
  has "uploading 4 files as one report: a.out cover/x.out cover/y.out my dir/c.out"
  has "args=upload a.out cover/x.out cover/y.out my dir/c.out"
  calls 1
  # cover/sub.out is a directory: a glob may match it, an upload must not.
  lacks "cover/sub.out"
  lacks "warning"
  has "uploaded 4 file(s)"

  # --- several files: which CLI generation takes them in one call
  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES='a.out, cover/*.out ,my dir/c.out' FAKE_GOCOV_VERSION=v0.41.0
  run 0 "an older CLI uploads one file per call, and warns that the last one counts"
  has "warning: gocov CLI v0.41.0 uploads one file at a time, so the 4 files of this step replace one another and only the last one counts"
  has "use gocov CLI v0.42.0 or newer (an orb release that defaults to it, or the version parameter)"
  has "its own gocov/upload step and its own part"
  has "args=upload a.out"
  has "args=upload cover/x.out"
  has "args=upload cover/y.out"
  has "args=upload my dir/c.out"
  calls 4
  lacks "files as one report:"
  has "uploaded 4 file(s)"

  for ver in v0.42.0 v0.43.1 v1.0.0 v0.42.0-rc.1 dev fake; do
    reset
    export GOCOV_TOKEN=secret GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=$ver
    run 0 "CLI 'gocov $ver' takes several files in one call"
    has "args=upload a.out b.out"
    calls 1
    lacks "warning"
  done

  for ver in v0.9.0 v0.40.2 v0.41.0; do
    reset
    export GOCOV_TOKEN=secret GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=$ver
    run 0 "CLI 'gocov $ver' takes one file per call"
    calls 2
    has "warning: gocov CLI $ver uploads one file at a time"
  done

  for ver in v0.41.0 v0.42.0; do
    reset
    export GOCOV_TOKEN=secret FAKE_GOCOV_VERSION=$ver
    run 0 "one file with CLI $ver: one call, no warning"
    has "gocov: uploading cov.out"
    has "args=upload cov.out"
    calls 1
    lacks "warning"
    lacks "files as one report:"
  done

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=v0.42.0 \
    GOCOV_ORB_FAIL_ON_GATE=1
  run 0 "several files in one call take -fail-on-gate"
  has "args=upload -fail-on-gate a.out b.out"
  calls 1

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=v0.42.0 \
    GOCOV_ORB_FAIL_ON_GATE=1 GOCOV_ORB_FAIL_ON_ERROR=0 FAKE_GOCOV_EXIT=3
  run 3 "several files in one call: a failed gate exits 3, even with fail_on_error false"
  has "error: coverage gate failed"
  lacks "upload(s) failed"
  calls 1

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=v0.42.0 FAKE_GOCOV_EXIT=1
  run 1 "several files in one call: a failed upload fails the step"
  has "error: the upload of 2 files failed"
  lacks "uploaded 2 file(s)"
  calls 1

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=v0.42.0 FAKE_GOCOV_EXIT=1 \
    GOCOV_ORB_FAIL_ON_ERROR=0
  run 0 "several files in one call: a failed upload warns when fail_on_error is false"
  has "warning: the upload of 2 files failed (fail_on_error is false"
  lacks "uploaded 2 file(s)"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=v0.42.0 FAKE_GOCOV_EXIT=4 \
    GOCOV_ORB_FAIL_ON_GATE=1
  run 1 "several files in one call: any other exit status is a failed upload"
  has "error: the upload of 2 files failed"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES='nope/*.out,cov.out'
  run 0 "a pattern that matches nothing warns, the rest upload"
  has "warning: no files match 'nope/*.out'"
  has "args=upload cov.out"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES='nope.out'
  run 1 "no file matched fails, before anything is downloaded"
  has "no coverage files matched: nope.out"
  downloads 0

  # --- the download
  reset
  export GOCOV_TOKEN=secret FAKE_RELEASE_DIR="$tampered"
  run 1 "a binary that does not match checksums.txt is never run"
  has "sha256 mismatch"
  lacks "GOCOV_CALLED"
  lacks "gocov fake"

  reset
  export GOCOV_TOKEN=secret FAKE_RELEASE_DIR="$tampered" GOCOV_ORB_FAIL_ON_ERROR=0
  run 0 "a checksum mismatch warns when fail_on_error is false, and still runs nothing"
  has "warning: sha256 mismatch"
  lacks "GOCOV_CALLED"
  lacks "gocov fake"

  reset
  export GOCOV_TOKEN=secret FAKE_RELEASE_DIR="$unlisted"
  run 1 "a binary checksums.txt does not list is never run"
  has "no checksum for gocov-"
  lacks "GOCOV_CALLED"

  reset
  export GOCOV_TOKEN=secret FAKE_RELEASE_DIR="$missing"
  run 1 "a release that does not exist fails, after four attempts"
  has "could not download gocov-"
  has "release v9.9.9"
  downloads 4
  has "SLEPT 2"
  has "SLEPT 4"
  has "SLEPT 6"
  lacks "GOCOV_CALLED"

  # GitHub's release downloads have answered with an HTTP error that
  # passes: the binary arrives on the third attempt, checksums.txt on its
  # first.
  reset
  export GOCOV_TOKEN=secret FAKE_CURL_FAILS=2
  run 0 "a download that fails twice is tried again, and the upload goes ahead"
  downloads 4
  has "the download failed, trying again in 2s (attempt 2 of 4)"
  has "the download failed, trying again in 4s (attempt 3 of 4)"
  lacks "attempt 4 of 4"
  calls 1

  reset
  export GOCOV_TOKEN=secret
  run 0 "a download that works the first time waits for nothing"
  downloads 2
  lacks "SLEPT"
  lacks "trying again"

  reset
  export GOCOV_TOKEN=secret
  EXTRA_PATH="$riscv"
  run 1 "an architecture with no CLI build fails"
  has "unsupported executor architecture riscv64"
  downloads 0

  # --- fail_on_gate
  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1
  run 0 "fail_on_gate is passed as -fail-on-gate"
  has "args=upload -fail-on-gate cov.out"
  has "fail_on_gate: the step fails"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=true
  run 0 "fail_on_gate is read as a word too"
  has "args=upload -fail-on-gate cov.out"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1 FAKE_GOCOV_EXIT=3
  run 3 "a failed gate fails the step with exit 3"
  has "error: coverage gate failed"
  lacks "upload(s) failed"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1 FAKE_GOCOV_EXIT=3 GOCOV_ORB_FAIL_ON_ERROR=0
  run 3 "a failed gate still fails when fail_on_error is false"
  has "coverage gate failed"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1 GOCOV_ORB_FAIL_ON_ERROR=0 FAKE_GOCOV_EXIT=1
  run 0 "fail_on_gate leaves a failed upload soft under fail_on_error false"
  has "warning: 1 of 1 upload(s) failed"
  lacks "coverage gate failed"

  # With an older CLI, one call per file: the last upload that landed
  # decides, as the part it replaced holds the verdict.
  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1 GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=v0.41.0 \
    FAKE_GOCOV_EXIT_a_out=3 FAKE_GOCOV_EXIT_b_out=0
  run 0 "a later passing upload clears an earlier failed gate"
  lacks "coverage gate failed"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1 GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=v0.41.0 \
    FAKE_GOCOV_EXIT_a_out=0 FAKE_GOCOV_EXIT_b_out=3
  run 3 "a later failed gate overrides an earlier pass"
  has "coverage gate failed"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1 GOCOV_ORB_FILES=a.out,b.out FAKE_GOCOV_VERSION=v0.41.0 \
    FAKE_GOCOV_EXIT_a_out=3 FAKE_GOCOV_EXIT_b_out=1
  run 3 "a failed gate wins over a failed upload, which is warned about"
  has "warning: 1 of 2 upload(s) failed"
  has "coverage gate failed"

  # --- test results: after the coverage, whatever became of it, and never
  # a change to the step's exit status
  reset
  export GOCOV_TOKEN=secret
  run 0 "no test_results: no upload-tests, and the CLI is not asked about it"
  test_calls 0
  probes 0
  lacks "test results"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS=' junit/*.xml, my dir/t.xml ,' \
    GOCOV_ORB_SERVER=https://gocov.example GOCOV_ORB_PART=backend
  run 0 "test results go up after the coverage, every match in one call, with its token, server and part"
  has "uploading test results: junit/e2e.xml junit/unit.xml my dir/t.xml"
  has "GOCOV_TESTS_CALLED token=secret server=https://gocov.example part=backend args=junit/e2e.xml junit/unit.xml my dir/t.xml"
  before "GOCOV_CALLED" "GOCOV_TESTS_CALLED"
  before "uploaded 1 file(s)" "GOCOV_TESTS_CALLED"
  calls 1
  test_calls 1
  probes 1
  # junit/dir.xml is a directory: a glob may match it, an upload must not.
  lacks "dir.xml"
  lacks "warning"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS=junit/unit.xml GOCOV_ORB_FILES=a.out,b.out \
    FAKE_GOCOV_VERSION=v0.42.0
  run 0 "test results follow several coverage files in one upload"
  before "uploaded 2 file(s)" "GOCOV_TESTS_CALLED"
  has "args=junit/unit.xml"
  test_calls 1

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS=junit/unit.xml FAKE_GOCOV_EXIT=1
  run 1 "test results go up after a failed coverage upload, which still fails the step"
  before "error: 1 of 1 upload(s) failed" "GOCOV_TESTS_CALLED"
  test_calls 1

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS=junit/unit.xml FAKE_GOCOV_EXIT=1 \
    GOCOV_ORB_FAIL_ON_ERROR=0
  run 0 "test results go up after a failed coverage upload that only warns"
  before "warning: 1 of 1 upload(s) failed" "GOCOV_TESTS_CALLED"
  test_calls 1

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS=junit/unit.xml GOCOV_ORB_FAIL_ON_GATE=1 \
    FAKE_GOCOV_EXIT=3
  run 3 "test results go up after a failed gate, which still exits 3"
  before "coverage gate failed" "GOCOV_TESTS_CALLED"
  test_calls 1

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS=junit/unit.xml FAKE_GOCOV_TESTS_EXIT=1
  run 0 "a failed test-results upload only warns, with fail_on_error on"
  has "warning: the test-results upload failed (see above); test results never fail the step"
  has "uploaded 1 file(s)"
  test_calls 1

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS=junit/unit.xml GOCOV_ORB_FAIL_ON_GATE=1 \
    FAKE_GOCOV_EXIT=3 FAKE_GOCOV_TESTS_EXIT=1
  run 3 "a failed test-results upload leaves a failed gate's exit 3 alone"
  has "warning: the test-results upload failed"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS=junit/unit.xml FAKE_GOCOV_NO_TESTS=1 \
    FAKE_GOCOV_VERSION=v0.44.0
  run 0 "a CLI without upload-tests warns, and uploads the coverage alone"
  has "warning: gocov CLI v0.44.0 has no upload-tests command, so the test results were not uploaded: use a newer gocov CLI (an orb release that defaults to one, or the version parameter)"
  has "uploaded 1 file(s)"
  calls 1
  test_calls 0
  probes 1

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS='nope/*.xml, missing.xml'
  run 0 "test results that match nothing warn, and the CLI is not asked about them"
  has "warning: no test-results files match 'nope/*.xml'"
  has "warning: no test-results files match 'missing.xml'"
  has "warning: no test results matched: nope/*.xml, missing.xml"
  has "uploaded 1 file(s)"
  test_calls 0
  probes 0

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS='nope.xml,junit/unit.xml'
  run 0 "a test-results pattern that matches nothing warns, the rest upload"
  has "warning: no test-results files match 'nope.xml'"
  has "args=junit/unit.xml"
  lacks "no test results matched"

  reset
  export CIRCLE_PR_NUMBER=42 GOCOV_ORB_TEST_RESULTS=junit/unit.xml
  run 0 "a fork's build without a token uploads no test results either"
  has "Skipping the coverage upload"
  lacks "warning"
  test_calls 0
  probes 0
  downloads 0

  # The trap is set once the CLI is verified: a binary that does not match
  # its checksum is never asked anything.
  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_TEST_RESULTS=junit/unit.xml FAKE_RELEASE_DIR="$tampered"
  run 1 "a CLI that fails its checksum uploads no test results"
  has "sha256 mismatch"
  test_calls 0
  probes 0
}

for SH in sh bash; do
  cases
done

if [ "$fails" -ne 0 ]; then
  echo "$fails assertion(s) failed"
  exit 1
fi
echo "all upload.sh tests passed"
