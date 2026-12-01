# Changelog

## 1.1.0

- Pin gocov CLI v0.42.0 (was v0.41.0).

## 1.0.0

- Pin gocov CLI v0.41.0, the first release that detects CircleCI builds.
- The `upload` command: download the pinned CLI for the executor (Linux or
  macOS, amd64 or arm64), verify its sha256 against the release's
  `checksums.txt`, and upload every file matching `files`.
- A build of a pull request from a fork, which has no token, skips the
  upload and passes.
