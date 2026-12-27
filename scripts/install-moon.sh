#!/usr/bin/env bash
set -euo pipefail

prefix=${1:?usage: bash scripts/install-moon.sh DIRECTORY}
revision=1.0.0-rc3%2B59b6157b9
base=https://cli.moonbitlang.com
mkdir -p "$prefix/lib"
scratch=$(mktemp -d)
trap 'rm -f "$scratch/moon.tar.gz" "$scratch/core.tar.gz"; rmdir "$scratch"' EXIT
curl -fsSL --retry 3 "$base/binaries/$revision/moonbit-linux-x86_64.tar.gz" -o "$scratch/moon.tar.gz"
curl -fsSL --retry 3 "$base/cores/core-$revision.tar.gz" -o "$scratch/core.tar.gz"
(cd "$scratch" && sha256sum --check <<'SHA256'
578dae6dfa7abb5d2a3e7c5072457daeacfeb0ae025623a987a576d43cc10e74  moon.tar.gz
29b5deb23d0deee17dfac59f71a68e74df41d5c6fc3a94a8029a50404c88c5e8  core.tar.gz
SHA256
)
tar -xzf "$scratch/moon.tar.gz" -C "$prefix"
tar -xzf "$scratch/core.tar.gz" -C "$prefix/lib"
find "$prefix/bin" -type f -exec chmod a+x {} +
export MOON_HOME="$prefix"
export PATH="$prefix/bin:$PATH"
moon -C "$prefix/lib/core" bundle --warn-list -a --all
moon version --all
moonc -v | grep -F "v1.0.0-rc3+59b6157b9"
