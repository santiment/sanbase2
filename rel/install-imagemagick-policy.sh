#!/bin/sh
# Installs rel/imagemagick-policy.xml as the system ImageMagick policy and checks
# that ImageMagick actually loads it. Used by Dockerfile, Dockerfile-dev and
# Dockerfile-test.
#
# The config dir is versioned (/etc/ImageMagick-6 for IM6, /etc/ImageMagick-7
# for IM7), and a policy file written to the wrong dir is silently ignored,
# which would leave every coder reachable. So pick the dir that exists and fail
# loudly if the coder allowlist is not in effect afterwards.
#
# Usage: install-imagemagick-policy.sh <path-to-policy.xml>
set -eu

policy="$1"

set -- /etc/ImageMagick-*
if [ "$#" -ne 1 ] || [ ! -d "$1" ]; then
  echo "expected exactly one /etc/ImageMagick-* dir, found: $*" >&2
  exit 1
fi
dir="$1"

cp "$policy" "$dir/policy.xml"

# The mogrify Elixir library shells out to these binaries by default
for bin in convert mogrify identify; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "ImageMagick binary '$bin' not found (needed by the mogrify library)" >&2
    exit 1
  fi
done

if ! convert -list policy 2>/dev/null | grep -qF '{GIF,JPEG,PNG,WEBP}'; then
  echo "ImageMagick did not load $dir/policy.xml; loaded policies:" >&2
  convert -list policy >&2 || true
  exit 1
fi

echo "ImageMagick policy installed in $dir"
