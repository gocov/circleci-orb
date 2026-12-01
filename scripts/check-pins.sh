#!/usr/bin/env bash
# The orb installs one gocov CLI release: the `version` parameter's default
# in src/commands/upload.yml. That default is the pin, and it is
# authoritative; this fails CI when anything else in the repo (the README
# table, an example, the pipeline) names a different CLI release.
#
# Deliberately not checked: whether that default is the newest gocov
# release. Between a CLI release and the bump that follows it the pin is
# legitimately one behind; scripts/verify-release.sh in the gocov repo
# holds the wrappers level with the CLI, after the release exists.
set -euo pipefail

cd "$(dirname "$0")/.."

default=$(sed -n 's/^ *default: *\(v[0-9]*\.[0-9]*\.[0-9]*\) *$/\1/p' src/commands/upload.yml)
if [ -z "$default" ]; then
  echo "check-pins: no 'default: vX.Y.Z' found in src/commands/upload.yml." >&2
  exit 1
fi
if [ "$(echo "$default" | wc -l | tr -d ' ')" -ne 1 ]; then
  echo "check-pins: src/commands/upload.yml has more than one version-shaped default:" >&2
  printf '%s\n' "$default" | sed 's/^/  /' >&2
  exit 1
fi

# --untracked: a file not committed yet is checked like any other.
# shellcheck disable=SC2016 # the backticks are Markdown's, matched literally
pins=$(git grep --untracked -InEo \
  -e 'releases/download/v[0-9]+\.[0-9]+\.[0-9]+' \
  -e '`v[0-9]+\.[0-9]+\.[0-9]+`' \
  -e 'version: *v[0-9]+\.[0-9]+\.[0-9]+' \
  -- ':!scripts/check-pins.sh' ':!CHANGELOG.md' || true)

bad=$(echo "$pins" | grep -F -v "$default" || true)
if [ -n "$bad" ]; then
  echo "check-pins: these pin a gocov CLI release other than the command's default ($default):" >&2
  printf '%s\n' "$bad" | sed 's/^/  /' >&2
  exit 1
fi

# The newest `## X.Y.Z` entry of CHANGELOG.md is the release the next tag
# publishes, and names the CLI it pins in the phrase every entry uses,
# "Pin gocov CLI v0.41.0 (was v0.40.0)". Only the first "gocov CLI vX" is
# matched, not the version it replaces. An entry that changes nothing
# about the CLI need not name one; one that contradicts the command fails.
# Lines waiting under `## Unreleased` are not an entry yet and are not
# read: the next bump PR moves them under its version, after the line that
# names the CLI. The same check runs in gocov-action, upload-pipe and
# gitlab-component.
version=$(sed -n 's/^## \([0-9][0-9.]*\) *$/\1/p' CHANGELOG.md | head -1)
if [ -z "$version" ]; then
  echo "check-pins: no '## X.Y.Z' heading in CHANGELOG.md." >&2
  exit 1
fi
claimed=$(awk '/^## /{f = /^## [0-9]/; n += f} f && n==1' CHANGELOG.md | sed -n 's/.*gocov CLI \(v[0-9][0-9.]*[0-9]\).*/\1/p' | head -1)
if [ -n "$claimed" ] && [ "$claimed" != "$default" ]; then
  echo "check-pins: CHANGELOG.md's $version entry says it pins $claimed, but src/commands/upload.yml pins $default." >&2
  exit 1
fi

echo "check-pins: CLI pinned at $default in src/commands/upload.yml${claimed:+ (as CHANGELOG.md $version says)}; $(echo "$pins" | grep -c . | tr -d ' ') other pin(s) agree"
