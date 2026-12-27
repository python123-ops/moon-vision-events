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
# Exercise the registry README code verbatim, alongside the executable.
mkdir usage
for part in 1 2; do
  awk -v n="$part" '/^~~~moonbit$/ { block++; next } /^~~~$/ && block == n { exit } block == n' \
    "$repo/PACKAGE.md" > "snippet-$part"
  test -s "snippet-$part"
done
mv snippet-1 usage/moon.pkg
mv snippet-2 usage/gate_test.mbt

module=python123-ops/moon-vision-events
version=$(awk -F'"' '/^version = / {print $2}' "$repo/moon.mod")
if [[ ${1:-} == --published ]]; then
  # The installation snippet tracks the stable release during development.
  version=$(awk -F@ '/^moon add python123-ops\/moon-vision-events@/ {print $2}' "$repo/PACKAGE.md")
  if [[ ${GITHUB_REF_TYPE:-} == tag ]]; then
    test "v$version" = "$GITHUB_REF_NAME"
  fi
fi
test -n "$version"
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
if [[ ${1:-} == --published ]]; then
  installed=".mooncakes/$module"
  if ! grep -Fxq "version = \"$version\"" "$installed/moon.mod"; then
    echo "expected $module@$version from the registry" >&2
    exit 1
  fi
  test -s "$installed/README.md"
  cmp "$repo/PACKAGE.md" "$installed/PACKAGE.md"
fi
moon test usage --target native --deny-warn
moon run . --target native --deny-warn
