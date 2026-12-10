#!/usr/bin/env bash
set -euo pipefail

prefix=${1:?usage: bash scripts/install-moon.sh DIRECTORY}
revision=0.10.20%2B65efd5b93
base=https://cli.moonbitlang.com
mkdir -p "$prefix/lib"
scratch=$(mktemp -d)
trap 'rm -f "$scratch/moon.tar.gz" "$scratch/core.tar.gz"; rmdir "$scratch"' EXIT
curl -fsSL --retry 3 "$base/binaries/$revision/moonbit-linux-x86_64.tar.gz" -o "$scratch/moon.tar.gz"
curl -fsSL --retry 3 "$base/cores/core-$revision.tar.gz" -o "$scratch/core.tar.gz"
tar -xzf "$scratch/moon.tar.gz" -C "$prefix"
tar -xzf "$scratch/core.tar.gz" -C "$prefix/lib"
find "$prefix/bin" -type f -exec chmod a+x {} +
export MOON_HOME="$prefix"
export PATH="$prefix/bin:$PATH"
moon -C "$prefix/lib/core" bundle --warn-list -a --all
moon version --all
