#!/usr/bin/env bash
# Unit tests for src/scripts/upload.sh: the token, fork, file, checksum and
# gate logic, with no network. test/stub_curl.sh stands in for curl and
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
mkdir -p "$bin" "$release" "$work/cover" "$work/my dir" "$work/cover/sub.out"
cp test/stub_curl.sh "$bin/curl"
chmod +x "$bin/curl"

# The fake CLI prints the token, server, part and ignore list it saw in the
# environment and its arguments, then exits with $FAKE_GOCOV_EXIT_<file>
# for that file (a.out reads FAKE_GOCOV_EXIT_a_out), else $FAKE_GOCOV_EXIT,
# so a multi-file case can fail one upload and not the other.
cat >"$scratch/gocov" <<'FAKE'
#!/bin/sh
if [ "$1" = version ]; then echo "gocov fake"; exit 0; fi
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

fails=0
OUT=""
SH="sh"
EXTRA_PATH=""

# reset clears everything the script reads, then sets the variables the
# command always provides, at its defaults, as CircleCI renders them: a
# boolean arrives as 1 or 0. Each case sets the rest before calling run.
reset() {
  unset GOCOV_TOKEN MY_TOKEN GOCOV_SERVER GOCOV_PART GOCOV_IGNORE CIRCLE_PR_NUMBER \
    FAKE_GOCOV_EXIT FAKE_GOCOV_EXIT_a_out FAKE_GOCOV_EXIT_b_out
  export GOCOV_ORB_FILES=cov.out GOCOV_ORB_TOKEN_VAR=GOCOV_TOKEN GOCOV_ORB_PART='' \
    GOCOV_ORB_IGNORE='' GOCOV_ORB_SERVER='' GOCOV_ORB_FAIL_ON_ERROR=1 \
    GOCOV_ORB_FAIL_ON_GATE=0 GOCOV_ORB_VERSION=v9.9.9
  export FAKE_RELEASE_DIR="$release" FAKE_CURL_LOG="$scratch/curl.log"
  EXTRA_PATH=""
  : >"$FAKE_CURL_LOG"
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
downloads() { # downloads <count>: how many URLs the script asked curl for
  local n
  n=$(grep -c . "$FAKE_CURL_LOG" || true)
  [ "$n" = "$1" ] || { echo "  FAIL: $n download(s), want $1"; fails=$((fails + 1)); }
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
  export GOCOV_TOKEN=secret GOCOV_ORB_FILES='a.out, cover/*.out ,my dir/c.out'
  run 0 "comma-separated globs, trimmed, with a space in a path"
  has "args=upload a.out"
  has "args=upload cover/x.out"
  has "args=upload cover/y.out"
  has "args=upload my dir/c.out"
  # cover/sub.out is a directory: a glob may match it, an upload must not.
  lacks "cover/sub.out"
  has "uploaded 4 file(s)"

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
  run 1 "a release that does not exist fails"
  has "could not download gocov-"
  has "release v9.9.9"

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

  # The last upload that landed decides: the part it replaced holds the verdict.
  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1 GOCOV_ORB_FILES=a.out,b.out \
    FAKE_GOCOV_EXIT_a_out=3 FAKE_GOCOV_EXIT_b_out=0
  run 0 "a later passing upload clears an earlier failed gate"
  lacks "coverage gate failed"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1 GOCOV_ORB_FILES=a.out,b.out \
    FAKE_GOCOV_EXIT_a_out=0 FAKE_GOCOV_EXIT_b_out=3
  run 3 "a later failed gate overrides an earlier pass"
  has "coverage gate failed"

  reset
  export GOCOV_TOKEN=secret GOCOV_ORB_FAIL_ON_GATE=1 GOCOV_ORB_FILES=a.out,b.out \
    FAKE_GOCOV_EXIT_a_out=3 FAKE_GOCOV_EXIT_b_out=1
  run 3 "a failed gate wins over a failed upload, which is warned about"
  has "warning: 1 of 2 upload(s) failed"
  has "coverage gate failed"
}

for SH in sh bash; do
  cases
done

if [ "$fails" -ne 0 ]; then
  echo "$fails assertion(s) failed"
  exit 1
fi
echo "all upload.sh tests passed"
