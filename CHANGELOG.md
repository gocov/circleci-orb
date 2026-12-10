# Changelog

Changes merged since the last release wait under `## Unreleased`; the
next release moves them under its version.

## 1.5.0

- Pin gocov CLI v0.45.1 (was v0.45.0).

## 1.4.0

- Pin gocov CLI v0.45.0 (was v0.44.0).
- A `test_results` parameter: JUnit XML reports, comma-separated paths
  and globs, uploaded with `gocov upload-tests` after the coverage, with
  the same token, server and part, for gocov's list of slowest tests. They
  go up whatever became of the coverage upload, and never fail the step:
  no match, a CLI without the command or a failed upload only warns.

## 1.3.0

- Pin gocov CLI v0.44.0 (was v0.43.0).

## 1.2.0

- Pin gocov CLI v0.43.0 (was v0.42.0).
- The CLI download is tried up to four times, a few seconds apart,
  whatever the failure. It used to give up at once on an HTTP error that
  curl does not retry, and with wget on any failure.

## 1.1.0

- Pin gocov CLI v0.42.0 (was v0.41.0).
- Several files in one step are now one upload, merged into one report: a
  line any of them covers is covered. Each used to be its own upload,
  replacing the one before, so only the last file counted. The files must
  share a format; reports of different formats are separate steps, each
  with its own `part`.
- With a `version` older than v0.42.0 the files still go up one at a time,
  and the step warns that only the last one counts.

## 1.0.0

- Pin gocov CLI v0.41.0, the first release that detects CircleCI builds.
- The `upload` command: download the pinned CLI for the executor (Linux or
  macOS, amd64 or arm64), verify its sha256 against the release's
  `checksums.txt`, and upload every file matching `files`.
- A build of a pull request from a fork, which has no token, skips the
  upload and passes.
