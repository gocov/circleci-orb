#!/bin/sh
# Stands in for curl in the tests, first on PATH: serves the gocov release
# asset the upload script asks for out of $FAKE_RELEASE_DIR, and appends
# every URL it was asked for to $FAKE_CURL_LOG, so a test can also assert
# where the script downloads from. A missing asset exits 22, as `curl -f`
# does on a 404, and so do the first $FAKE_CURL_FAILS requests of a test
# that sets it, as on an HTTP error that passes.
out=
url=
while [ $# -gt 0 ]; do
  case $1 in
    -o) out=$2; shift ;;
    --retry | --retry-delay) shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
echo "$url" >>"$FAKE_CURL_LOG"
if [ -n "${FAKE_CURL_FAILS:-}" ] && [ "$(grep -c . "$FAKE_CURL_LOG")" -le "$FAKE_CURL_FAILS" ]; then
  exit 22
fi
case $url in
  https://github.com/gocov/gocov/releases/download/v*/*) ;;
  *) echo "stub curl: not a gocov release URL: $url" >&2; exit 3 ;;
esac
[ -f "$FAKE_RELEASE_DIR/${url##*/}" ] || exit 22
cp "$FAKE_RELEASE_DIR/${url##*/}" "$out"
