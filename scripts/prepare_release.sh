#!/usr/bin/env bash
# Check a committed package or rehearse a candidate. Never publish from this script.
set -euo pipefail
unset CDPATH
if (( $# != 0 )); then
  echo "usage: bash scripts/prepare_release.sh" >&2
  exit 2
fi

cd "$(dirname "$0")/.."
commit=$(git rev-parse --verify HEAD)
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/source"
git archive "$commit" | tar -x -C "$work/source"
candidate=$(awk -F'"' '/^version = / {print $2}' "$work/source/moon.mod")
if [[ ! $candidate =~ ^([0-9]+\.[0-9]+\.[0-9]+)(-rc\.[0-9]+)?$ ]]; then
  echo "HEAD must be a release or release candidate (X.Y.Z or X.Y.Z-rc.N)" >&2
  exit 1
fi
target=${BASH_REMATCH[1]}

(
  cd "$work/source"
  python3 - "$commit" "$candidate" "$target" <<'PY'
from pathlib import Path
import re
import sys

commit, rc, target = sys.argv[1:]
module = "python123-ops/moon-vision-events"

# For a stable release, package exactly the committed files.
if rc == target:
    raise SystemExit(0)


def replace(name, old, new, count=1):
    path = Path(name)
    text = path.read_text(encoding="utf-8")
    if text.count(old) != count:
        raise SystemExit(f"check the release version markers in {name}")
    path.write_text(text.replace(old, new), encoding="utf-8")


replace("moon.mod", f'version = "{rc}"', f'version = "{target}"')
replace("src/cmd/main.mbt", f"moon-vision-events {rc}", f"moon-vision-events {target}", 2)
for name in ("README.md", "PACKAGE.md"):
    path = Path(name)
    text = path.read_text(encoding="utf-8")
    if rc not in text:
        raise SystemExit(f"missing release candidate version in {name}")
    path.write_text(text.replace(rc, target), encoding="utf-8")
replace("PACKAGE.md", "Run the following inside a MoonBit module.",
        "The following command targets the future release. This ZIP is a local preview.")
install = f"moon add {module}@"
pins = [line for line in Path("PACKAGE.md").read_text(encoding="utf-8").splitlines() if line.startswith(install)]
if len(pins) != 1 or not re.fullmatch(r"\d+\.\d+\.\d+", pins[0][len(install):]):
    raise SystemExit("expected one stable package installation command")
replace("PACKAGE.md", pins[0], install + target)
stable = pins[0][len(install):]
project = f"https://github.com/{module}"
replace("README.md", f"已有 MoonBit 模块时，在模块内运行 `{pins[0]}`",
        f"正式发布后可在 MoonBit 模块内运行 `{install}{target}`")
replace("README.md", f"[调用示例]({project}/blob/v{stable}/PACKAGE.md)", "[调用示例](PACKAGE.md)")
guide = Path("PACKAGE.md")
text = guide.read_text(encoding="utf-8")
for route in ("tree", "blob"):
    text = text.replace(f"{project}/{route}/v{stable}", f"{project}/{route}/{commit}")
guide.write_text(text, encoding="utf-8")

# The registry ZIP omits evaluation data and deployment scripts.
for name in ("README.md", "THIRD_PARTY.md"):
    path = Path(name)
    text = path.read_text(encoding="utf-8")
    text = re.sub(r"\]\((?=(?:scripts/|verification/|verification\.json|requirements\.txt|Dockerfile|"
                  r"ACCEPTANCE\.md|CAMERA-AUDIT\.md|CROSSING-AUDIT\.md|examples/[^)]*\.py))",
                  f"](https://github.com/{module}/blob/{commit}/", text)
    path.write_text(text, encoding="utf-8")
PY

  test "$(moon run src/cmd --target native --deny-warn -- --version)" = "moon-vision-events $target"
  moon package --target-dir "$work/dist"
)
archive="$work/dist/publish/python123-ops-moon-vision-events-$target.zip"
bash scripts/verify_consumer.sh --archive "$archive"
python3 - "$work/source" "$archive" "$commit" "$candidate" "$target" <<'PY'
import hashlib
import json
import re
from pathlib import Path
import sys
from zipfile import ZipFile

root, archive = map(Path, sys.argv[1:3])
commit, candidate, target = sys.argv[3:]
preview = candidate != target
module = "python123-ops/moon-vision-events"
required = {"moon.mod", "README.md", "PACKAGE.md", "LICENSE", "THIRD_PARTY.md"}
if not preview:
    guide = (root / "PACKAGE.md").read_text(encoding="utf-8")
    readme = (root / "README.md").read_text(encoding="utf-8")
    pin = f"moon add {module}@{target}"
    if [line for line in guide.splitlines() if line.startswith(f"moon add {module}@")] != [pin] or pin not in readme:
        raise SystemExit("installation instructions must match the release")

for folder in ("src", "examples"):
    required.update(p.relative_to(root).as_posix() for p in (root / folder).rglob("*")
                    if p.is_file() and (p.suffix in (".mbt", ".mbti") or p.name == "moon.pkg"))
with ZipFile(archive) as package:
    names = package.namelist()
    if len(names) != len(set(names)) or not required.issubset(names):
        raise SystemExit("duplicate or missing package files")
    for name in names:
        if name not in required and not name.startswith(("src/", "examples/")):
            raise SystemExit(f"unexpected file in module package: {name}")
        if package.read(name) != (root / name).read_bytes():
            raise SystemExit(f"archived file differs from source: {name}")
    for name in ("README.md", "PACKAGE.md", "THIRD_PARTY.md"):
        for link in re.findall(r"\]\(([^)]+)\)", package.read(name).decode()):
            path = link.split("#", 1)[0]
            if not path or path.startswith(("https://", "http://")):
                continue
            if path not in names and not any(item.startswith(path + "/") for item in names):
                raise SystemExit(f"{name} links outside the module archive: {link}")

digest = hashlib.sha256(archive.read_bytes()).hexdigest()
out = Path("_build/release-preview" if preview else "_build/release")
out.mkdir(parents=True, exist_ok=True)
# A workbench-only commit can have the same ZIP bytes but a different source manifest.
suffix = f"{'-preview' if preview else ''}-{commit[:12]}-{digest[:12]}"
zip_path = out / f"moon-vision-events-{target}{suffix}.zip"
manifest = {"preview_only": preview, "module": module,
            "source_commit": commit, "candidate_version": candidate, "target_version": target,
            "archive": zip_path.as_posix(), "sha256": digest, "files": len(names)}
for path, data in ((zip_path, archive.read_bytes()),
                   (zip_path.with_suffix(".json"), (json.dumps(manifest, indent=2) + "\n").encode())):
    if not path.exists():
        with path.open("xb") as output:
            output.write(data)
    elif path.read_bytes() != data:
        raise SystemExit(f"conflicting package file: {path}")
    print(path)
PY
