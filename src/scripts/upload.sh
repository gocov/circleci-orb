#!/bin/sh
# The orb's `upload` command: downloads the pinned gocov CLI release for
# this executor, verifies its sha256 against the checksums.txt published
# with the same release, and uploads the files matching the comma-separated
# globs. Only github.com/gocov/gocov/releases is contacted for the download.
#
# The files of one step are sent as one upload, which the server merges
# into one report, by a single `gocov upload f1 f2 ...`: the CLI takes
# several files from v0.42.0 on. An older CLI (an older `version`) takes
# one file per call, and every call lands in the same part, replacing the
# one before; with several files the script then uploads them one by one,
# as it always did, and warns that only the last one counts.
#
# With test_results set, the JUnit XML reports it matches go up after the
# coverage, by one `gocov upload-tests r1 r2 ...`, whatever became of the
# coverage upload: an EXIT trap runs it on the way out, once the CLI is
# installed. Test results never change the step's exit status: a pattern
# that matches nothing, a CLI without the command or an upload that failed
# is a warning, whatever fail_on_error says.
#
# The command's parameters arrive as $GOCOV_ORB_*, never spliced into this
# text, so no parameter value can inject shell. The token, server, part and
# ignore list reach the CLI through its own environment variables (never
# argv, so the token cannot leak through a process listing); commit,
# branch, repository and pull request are detected by the CLI from
# CircleCI's variables, and nothing here passes them.
#
# POSIX sh on purpose: CircleCI runs a step under bash where the image has
# one and under /bin/sh where it does not (Alpine), and this must work in
# both. No here-documents or here-strings either: packed into the orb, two
# less-than signs in a row read as the start of a CircleCI parameter.
set -eu

# A boolean parameter reaches the environment as 1 or 0; true and false are
# accepted too, for anyone running the script by hand.
on() { [ "$1" = 1 ] || [ "$1" = true ]; }

soft=0
on "${GOCOV_ORB_FAIL_ON_ERROR:-true}" || soft=1

# Everything that is not the coverage gate fails through here, so
# fail_on_error decides whether it fails the step or only warns.
fail() {
  if [ "$soft" -eq 1 ]; then
    echo "gocov: warning: $1 (fail_on_error is false, not failing the step)" >&2
    exit 0
  fi
  echo "gocov: error: $1" >&2
  exit 1
}

# --- the token: the parameter names the variable that holds it
token_var=${GOCOV_ORB_TOKEN_VAR:-GOCOV_TOKEN}
case $token_var in
  # Not echoed back: a value that is no variable name may be a pasted token.
  [!A-Za-z_]* | *[!A-Za-z0-9_]*)
    fail "the token parameter takes the name of an environment variable, not the token" ;;
esac
token=
eval "token=\${$token_var:-}"

if [ -z "$token" ]; then
  # CircleCI sets CIRCLE_PR_NUMBER only on builds of pull requests from
  # forks, and keeps the project's secrets out of them unless the project
  # opted in. There is nothing to upload with, and a contributor's build
  # must never break over coverage: skip, whatever fail_on_error and
  # fail_on_gate say, and before anything is downloaded.
  if [ -n "${CIRCLE_PR_NUMBER:-}" ]; then
    echo "gocov: no upload token: this is a build of a pull request from a fork, which CircleCI gives no project secrets. Skipping the coverage upload."
    exit 0
  fi
  fail "no upload token: \$$token_var is empty. Add it under Project Settings > Environment Variables, or in a context the job names"
fi
export GOCOV_TOKEN="$token"

# Exported only when set: an empty parameter must not shadow a GOCOV_SERVER,
# GOCOV_PART or GOCOV_IGNORE the job or a context already carries.
[ -z "${GOCOV_ORB_SERVER:-}" ] || export GOCOV_SERVER="$GOCOV_ORB_SERVER"
[ -z "${GOCOV_ORB_PART:-}" ] || export GOCOV_PART="$GOCOV_ORB_PART"
[ -z "${GOCOV_ORB_IGNORE:-}" ] || export GOCOV_IGNORE="$GOCOV_ORB_IGNORE"

# --- the files: every match of the comma-separated globs, found before the
# download so that a wrong path costs no network. The patterns become the
# positional parameters, the matches are appended behind them, and the
# patterns are then shifted away.
files=${GOCOV_ORB_FILES:-coverage.out}
# globstar is a bash >= 4 feature; anywhere else "**" matches one level, as
# "*" does.
# shellcheck disable=SC3044 # bash only, and only bash reaches it
[ -z "${BASH_VERSION:-}" ] || shopt -s globstar 2>/dev/null || true
oldifs=$IFS
set -f
IFS=,
# shellcheck disable=SC2086 # unquoted on purpose: split on the commas
set -- $files
set +f
# No field splitting from here on: a pattern is expanded as a glob and
# keeps the spaces a path may hold.
IFS=
patterns=$#
for pat in "$@"; do
  pat=$(printf '%s' "$pat" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  [ -n "$pat" ] || continue
  matched=0
  # shellcheck disable=SC2086 # unquoted on purpose: glob expansion
  for f in $pat; do
    [ -f "$f" ] || continue
    matched=1
    set -- "$@" "$f"
  done
  [ "$matched" -eq 1 ] || echo "gocov: warning: no files match '$pat'" >&2
done
IFS=$oldifs
shift "$patterns"
[ $# -gt 0 ] || fail "no coverage files matched: $files"

# --- install: the release binary for this executor, checksum-verified
version=${GOCOV_ORB_VERSION:-}
[ -n "$version" ] || fail "no gocov CLI version to download: the version parameter is empty"
case $(uname -s) in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) fail "unsupported executor OS $(uname -s): the orb runs on Linux and macOS" ;;
esac
case $(uname -m) in
  x86_64 | amd64) arch=amd64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *) fail "unsupported executor architecture $(uname -m)" ;;
esac
asset="gocov-$os-$arch"
base="https://github.com/gocov/gocov/releases/download/$version"

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

# fetch <url> <file>: up to four attempts, a little further apart each
# time, whatever the failure was. curl's own --retry gives up at once on an
# answer it does not know as transient, and GitHub's release downloads
# have given CircleCI such answers (an HTTP 618); wget does not retry an
# HTTP error at all. -f keeps an HTTP error, such as a release that does
# not exist, a failure once the attempts are spent.
fetch() {
  attempt=1
  while :; do
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL -o "$2" "$1" && return 0
    elif command -v wget >/dev/null 2>&1; then
      wget -q -O "$2" "$1" && return 0
    else
      fail "neither curl nor wget is installed in this executor"
    fi
    [ "$attempt" -lt 4 ] || return 1
    echo "gocov: the download failed, trying again in $((attempt * 2))s (attempt $((attempt + 1)) of 4)" >&2
    sleep $((attempt * 2))
    attempt=$((attempt + 1))
  done
}

# sha256sum on Linux, shasum on macOS. Prints nothing when neither exists.
sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  else
    shasum -a 256 "$1"
  fi | awk '{print $1}'
}

echo "gocov: downloading $base/$asset"
fetch "$base/$asset" "$dir/$asset" ||
  fail "could not download $asset from gocov/gocov release $version"
fetch "$base/checksums.txt" "$dir/checksums.txt" ||
  fail "could not download checksums.txt from gocov/gocov release $version"

want=$(awk -v f="$asset" '$2 == f {print $1}' "$dir/checksums.txt")
[ -n "$want" ] || fail "no checksum for $asset in release $version"
got=$(sha256 "$dir/$asset" 2>/dev/null) || got=
[ -n "$got" ] || fail "could not compute the sha256 of $asset: neither sha256sum nor shasum is installed in this executor"
[ "$want" = "$got" ] || fail "sha256 mismatch for $asset: want $want, got $got"

mv "$dir/$asset" "$dir/gocov"
chmod +x "$dir/gocov"
cli=$("$dir/gocov" version) || fail "the downloaded $asset does not run on this executor"
echo "$cli"

# The CLI prints "gocov vX.Y.Z", and takes several files in one upload from
# v0.42.0 on. Anything that does not parse as vMAJOR.MINOR.PATCH (a
# development build prints "gocov dev") is taken to be newer.
multi=1
v=${cli#gocov v}
case $v in
  [0-9]*.[0-9]*.[0-9]*)
    major=${v%%.*}
    minor=${v#*.}
    minor=${minor%%.*}
    case $major$minor in
      *[!0-9]*) ;;
      *) [ "$major" -gt 0 ] || [ "$minor" -ge 42 ] || multi=0 ;;
    esac
    ;;
esac

# --- test results: every match of test_results's comma-separated globs,
# sent with one `gocov upload-tests`. It runs from the EXIT trap, after
# the step's status is settled, so it only ever warns and returns: no
# exit, no fail(), nothing that set -e could abort on. A function's
# positional parameters are its own, so the matches are gathered in them
# as the coverage files were, without touching the script's.
upload_test_results() {
  tr_value=${GOCOV_ORB_TEST_RESULTS:-}
  tr_ifs=$IFS
  set -f
  IFS=,
  # shellcheck disable=SC2086 # unquoted on purpose: split on the commas
  set -- $tr_value
  set +f
  IFS=
  tr_patterns=$#
  for tr_pat in "$@"; do
    tr_pat=$(printf '%s' "$tr_pat" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$tr_pat" ] || continue
    tr_matched=0
    # shellcheck disable=SC2086 # unquoted on purpose: glob expansion
    for tr_f in $tr_pat; do
      [ -f "$tr_f" ] || continue
      tr_matched=1
      set -- "$@" "$tr_f"
    done
    [ "$tr_matched" -eq 1 ] || echo "gocov: warning: no test-results files match '$tr_pat'" >&2
  done
  IFS=$tr_ifs
  shift "$tr_patterns"
  if [ $# -eq 0 ]; then
    echo "gocov: warning: no test results matched: $tr_value" >&2
    return 0
  fi
  # A CLI with the command answers -h with its usage and exit status 0;
  # one from before it refuses an unknown command with 1.
  if ! "$dir/gocov" upload-tests -h >/dev/null 2>&1; then
    echo "gocov: warning: gocov CLI ${cli#gocov } has no upload-tests command, so the test results were not uploaded: use a newer gocov CLI (an orb release that defaults to one, or the version parameter)" >&2
    return 0
  fi
  # The token, server and part reach it through the environment, as they
  # reach `gocov upload`.
  echo "gocov: uploading test results: $*"
  if ! "$dir/gocov" upload-tests "$@"; then
    echo "gocov: warning: the test-results upload failed (see above); test results never fail the step" >&2
  fi
  return 0
}

# From here on every way out (the end of the script, fail(), gate_failed)
# uploads the test results before the shell ends. An EXIT trap keeps the
# status the script exits with, in bash, dash and busybox sh alike, and
# the function always returns 0, so the step passes or fails on the
# coverage alone. Not before this point: until the CLI is verified and
# runs there is nothing to upload with.
[ -z "${GOCOV_ORB_TEST_RESULTS:-}" ] || trap 'upload_test_results; rm -rf "$dir"' EXIT

# --- upload
gate_flag=
if on "${GOCOV_ORB_FAIL_ON_GATE:-false}"; then
  gate_flag=-fail-on-gate
  echo "gocov: fail_on_gate: the step fails, with exit status 3, if the commit fails its coverage gate"
fi

# A failed gate is the verdict fail_on_gate asked to enforce, not upload
# plumbing, so it does not go through fail(): fail_on_error must not
# soften it.
gate_failed() {
  echo "gocov: error: coverage gate failed (see the gate: line above), failing the step with exit status 3" >&2
  exit 3
}

n=$#
if [ "$n" -gt 1 ] && [ "$multi" -eq 1 ]; then
  # One call, one upload, one exit status: 0 landed, 3 landed on a commit
  # failing its gate (only under -fail-on-gate), anything else did not land.
  echo "gocov: uploading $n files as one report: $*"
  rc=0
  "$dir/gocov" upload ${gate_flag:+"$gate_flag"} "$@" || rc=$?
  case $rc in
    0) ;;
    3) gate_failed ;;
    *) fail "the upload of $n files failed" ;;
  esac
  echo "gocov: uploaded $n file(s)"
  exit 0
fi

if [ "$n" -gt 1 ]; then
  echo "gocov: warning: gocov CLI v$v uploads one file at a time, so the $n files of this step replace one another and only the last one counts. To send them as one report, use gocov CLI v0.42.0 or newer (an orb release that defaults to it, or the version parameter); or upload each file with its own gocov/upload step and its own part." >&2
fi

# One file, or an older CLI: one call per file. Under -fail-on-gate the CLI
# exits 3 for an upload that landed on a commit failing its gate, and
# anything else for one that did not land. Every file here goes to the same
# part, and a part's newer upload replaces the older, so the last upload
# that landed holds the commit's verdict: exit 0 clears the flag, exit 3
# sets it, and any other exit leaves it alone.
failed=0
gate=0
for f in "$@"; do
  echo "gocov: uploading $f"
  rc=0
  "$dir/gocov" upload ${gate_flag:+"$gate_flag"} "$f" || rc=$?
  case $rc in
    0) gate=0 ;;
    3) gate=1 ;;
    *) failed=$((failed + 1)) ;;
  esac
done

if [ "$gate" -eq 1 ]; then
  [ "$failed" -eq 0 ] || echo "gocov: warning: $failed of $n upload(s) failed" >&2
  gate_failed
fi
[ "$failed" -eq 0 ] || fail "$failed of $n upload(s) failed"
echo "gocov: uploaded $n file(s)"
