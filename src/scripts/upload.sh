#!/bin/sh
# The orb's `upload` command: downloads the pinned gocov CLI release for
# this executor, verifies its sha256 against the checksums.txt published
# with the same release, and runs `gocov upload` once per file matching the
# comma-separated globs. Only github.com/gocov/gocov/releases is contacted
# for the download.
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

# -f keeps an HTTP error, such as a release that does not exist, a failure
# once the retries are spent.
fetch() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --retry-delay 2 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$2" "$1"
  else
    fail "neither curl nor wget is installed in this executor"
  fi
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
"$dir/gocov" version || fail "the downloaded $asset does not run on this executor"

# --- upload
gate_flag=
if on "${GOCOV_ORB_FAIL_ON_GATE:-false}"; then
  gate_flag=-fail-on-gate
  echo "gocov: fail_on_gate: the step fails, with exit status 3, if the commit fails its coverage gate"
fi

# Under -fail-on-gate the CLI exits 3 for an upload that landed on a commit
# failing its gate, and anything else for one that did not land. Every file
# here goes to the same part, and a part's newer upload replaces the older,
# so the last upload that landed holds the commit's verdict: exit 0 clears
# the flag, exit 3 sets it, and any other exit leaves it alone.
n=$#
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

# A failed gate is the verdict fail_on_gate asked to enforce, not upload
# plumbing, so it does not go through fail(): fail_on_error must not
# soften it.
if [ "$gate" -eq 1 ]; then
  [ "$failed" -eq 0 ] || echo "gocov: warning: $failed of $n upload(s) failed" >&2
  echo "gocov: error: coverage gate failed (see the gate: line above), failing the step with exit status 3" >&2
  exit 3
fi
[ "$failed" -eq 0 ] || fail "$failed of $n upload(s) failed"
echo "gocov: uploaded $n file(s)"
