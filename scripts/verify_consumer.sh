#!/usr/bin/env bash
set -euo pipefail
unset CDPATH

mode=${1:-}
if [[ $mode == --archive ]]; then
  if [[ $# != 2 || ! -f ${2:-} ]]; then
    echo "expected a local MoonBit ZIP after --archive" >&2
    exit 2
  fi
  archive=$2
elif [[ $# -gt 1 || ( $# == 1 && $mode != --published && $mode != --packaged ) ]]; then
  echo "usage: bash scripts/verify_consumer.sh [--packaged|--published|--archive ZIP]" >&2
  exit 2
fi

repo=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
source_dir=$repo
if [[ $mode == --packaged ]]; then
  # Use a fresh output directory so a previous build cannot supply the ZIP.
  (cd "$repo" && moon package --target-dir "$work/dist")
  archives=("$work"/dist/publish/*.zip)
  if [[ ${#archives[@]} -ne 1 || ! -f ${archives[0]} ]]; then
    echo "expected a single module archive" >&2
    exit 1
  fi
  archive=${archives[0]}
fi
if [[ $mode == --packaged || $mode == --archive ]]; then
  source_dir="$work/gateway"
  python3 -m zipfile -e "$archive" "$source_dir"
  for file in moon.mod README.md PACKAGE.md LICENSE THIRD_PARTY.md; do
    test -s "$source_dir/$file"
    if [[ $mode == --packaged ]]; then
      cmp "$repo/$file" "$source_dir/$file"
    fi
  done
fi

mkdir "$work/consumer"
cp "$source_dir/examples/consumer/"{main.mbt,moon.pkg} "$work/consumer/"
cd "$work/consumer"
module=python123-ops/moon-vision-events
grep -Fxq "name = \"$module\"" "$source_dir/moon.mod"
source_version=$(awk -F'"' '/^version = / {print $2}' "$source_dir/moon.mod")
version=$source_version
if [[ $mode == --published ]]; then
  # The installation snippet tracks the stable release during development.
  version=$(awk -F@ '/^moon add python123-ops\/moon-vision-events@/ {print $2}' "$source_dir/PACKAGE.md")
  if [[ ${GITHUB_REF_TYPE:-} == tag ]]; then
    test "v$version" = "$GITHUB_REF_NAME"
    test "$version" = "$source_version"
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

if [[ $mode == --published ]]; then
  moon update
else
  if [[ $source_dir == "$repo" ]]; then
    ln -s "$repo" ../gateway
  fi
  echo 'members = ["consumer", "gateway"]' > ../moon.work
fi
moon check . --target native --deny-warn --no-mbti
if [[ $mode == --published ]]; then
  installed=".mooncakes/$module"
  if ! grep -Fxq "version = \"$version\"" "$installed/moon.mod"; then
    echo "expected $module@$version from the registry" >&2
    exit 1
  fi
  test -s "$installed/README.md"
  if [[ $version == "$source_version" ]]; then
    cmp "$repo/README.md" "$installed/README.md"
    cmp "$repo/PACKAGE.md" "$installed/PACKAGE.md"
    for file in LICENSE THIRD_PARTY.md; do cmp "$repo/$file" "$installed/$file"; done
    diff -r "$repo/src" "$installed/src"
  fi
  source_dir=$installed
fi

# Exercise the snippets from the same package that supplies the engine.
mkdir usage
for part in 1 2; do
  awk -v n="$part" '/^~~~moonbit$/ { block++; next } /^~~~$/ && block == n { exit } block == n' \
    "$source_dir/PACKAGE.md" > "snippet-$part"
  test -s "snippet-$part"
done
mv snippet-1 usage/moon.pkg
mv snippet-2 usage/gate_test.mbt

tests=(usage)
if [[ $version == "$source_version" ]]; then
  # Only run source-version tests when the installed API is the same version.
  mkdir review
  cp "$source_dir/examples/consumer/review/"{moon.pkg,review_test.mbt} review/
  tests+=(review)
fi
moon test "${tests[@]}" --target native --deny-warn
moon run . --target native --deny-warn
