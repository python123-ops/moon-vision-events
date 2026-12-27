#!/usr/bin/env bash
set -euo pipefail
unset CDPATH

if [[ $# -gt 1 || ( $# == 1 && ${1:-} != --published ) ]]; then
  echo "usage: bash scripts/verify_consumer.sh [--published]" >&2
  exit 2
fi

repo=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/consumer"
cp "$repo/examples/consumer/"{main.mbt,moon.pkg} "$work/consumer/"
cd "$work/consumer"

module=python123-ops/moon-vision-events
version=0.3.0
cat >moon.mod <<EOF
name = "example/gate_consumer"
preferred_target = "native"
import {
  "$module@$version",
}
EOF

if [[ ${1:-} == --published ]]; then
  moon update
else
  # Resolve the same import from the checkout using a temporary workspace.
  ln -s "$repo" ../gateway
  echo 'members = ["consumer", "gateway"]' > ../moon.work
fi
moon check . --target native --deny-warn --no-mbti
if [[ ${1:-} == --published ]] && ! grep -Fxq "version = \"$version\"" ".mooncakes/$module/moon.mod"; then
  echo "expected $module@$version from the registry" >&2
  exit 1
fi
moon run . --target native --deny-warn
