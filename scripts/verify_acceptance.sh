#!/usr/bin/env bash
set -euo pipefail
unset CDPATH PYTHONOPTIMIZE
cd "$(dirname "$0")/.."
moon build --target native --release --deny-warn
exe=_build/native/release/build/cmd/cmd.exe
version=$(awk -F'"' '/^version = / {print $2}' moon.mod)
test "$("$exe" --version)" = "moon-vision-events $version"
mkdir -p _build/verification
"$exe" annotate examples/annotation.json > _build/verification/annotation.json
"$exe" diagnose examples/annotation.json examples/annotation-detections.ndjson > _build/verification/diagnosis.json
python3 - <<'PY'
import json
with open("_build/verification/diagnosis.json") as f:
    d = json.load(f)
assert d["interruptions"] == 1 and d["missed_boxes"] == 2
assert d["interruption_examples"][0]["track_id"] == 2
PY
"$exe" summarize verification/negative-v10.json > _build/verification/summary.json
rc=0
"$exe" summarize verification/slow-audit-v12.json > _build/verification/slow-summary.json || rc=$?
test "$rc" -eq 3
python3 - <<'PY'
import json
with open("_build/verification/slow-summary.json") as f:
    result = json.load(f)
assert not result["passed"] and result["occupancy_passed"] == 1
assert result["transitions"]["early"] == result["transitions"]["recovered"] == 1
assert result["transitions"]["lost"] == 0
PY
"$exe" summarize verification/width-audit-v13.json > _build/verification/width-summary.json
"$exe" review-line examples/annotation.json > _build/verification/line-review.json
rc=0
"$exe" summarize verification/refine-audit-v14.json > _build/verification/refine-summary.json || rc=$?
test "$rc" -eq 3
rc=0
"$exe" check-rollout examples/night-v14.json examples/night-v15.json \
  verification/rate-audit-v15.json > _build/verification/night-rollout.json || rc=$?
test "$rc" -eq 3
rc=0
"$exe" check-rollout examples/night-v15.json examples/night-v14.json \
  verification/rate-audit-v15.json > /dev/null 2>&1 || rc=$?
test "$rc" -eq 2
python3 - <<'PY'
import hashlib
import json
from pathlib import Path
root = Path("_build/verification")
rollout = json.loads((root / "night-rollout.json").read_text())
assert rollout["decision"] == "review" and rollout["ready_cameras"] == 0
camera, = rollout["cameras"]
line, = camera["lines"]
clip, = camera["failed_clips"]
assert clip["failed_lines"][0]["candidate"]["fn_count"] == 5 and clip["occupancy_passed"]
assert line["references"] == 37 and line["fn_count"] == 5 and line["failed_checks"] == ["line_limits"]
scene = json.loads(Path("verification/rate-tiny-v15.json").read_text())["scenes"]["stride_1"]["MVI_40793"]
assert scene["audit_sha256"] == hashlib.sha256(Path("verification/rate-audit-v15.json").read_bytes()).hexdigest()
assert scene["recovered"] == 1 and scene["lost"] == 0
lines = json.loads((root / "line-review.json").read_text())
labels = json.loads((root / "annotation.json").read_text())
assert len(lines["candidates"]) == 5
assert lines["candidates"][0]["crossings"] == len(labels["crossings"])
summary = json.loads((root / "refine-summary.json").read_text())
assert not summary["passed"] and summary["transitions"]["recovered"] == 1
assert summary["transitions"]["lost"] == 0
PY
for schema in {1..16}; do
  python3 scripts/verify.py --bundle-schema "$schema" --output "_build/verification/v$schema"
done
python3 scripts/acceptance.py --check --output _build/verification/demo
pilot=_build/verification/demo/pilot
"$exe" summarize verification/opening-audit-v16.json > _build/verification/opening-summary.json
"$exe" coverage "$pilot/v9.json" "$pilot/pilot.ndjson" "$pilot/occupancy.json" > _build/verification/full.json
rc=0
head -n 5 "$pilot/pilot.ndjson" | "$exe" coverage "$pilot/v9.json" - "$pilot/occupancy.json" \
  > _build/verification/partial.json || rc=$?
test "$rc" -eq 3
python3 - <<'PY'
import json
from pathlib import Path

root = Path("_build/verification")
opening = json.loads((root / "opening-summary.json").read_text())
assert opening["passed"] and opening["transitions"]["recovered"] == 1
assert opening["transitions"]["lost"] == 0 and opening["candidate"]["tp"] == 25
full = json.loads((root / "full.json").read_text())
assert full["passed"] and all(r["gap_count"] == 0 for r in full["regions"])
partial = json.loads((root / "partial.json").read_text())
assert not partial["passed"] and partial["failed_regions"] == [1, 2]
for r in partial["regions"]:
    assert r["unobserved_us"] == "100000"
    assert r["longest_gaps"] == [{"position": "trailing", "start_us": "400000", "end_us": "500000"}]
PY
"$exe" check-queue "$pilot/v10.json" examples/queue-v11.json \
  "$pilot/train.ndjson" "$pilot/train.json" "$pilot/day.ndjson" "$pilot/day.json" \
  > _build/verification/queue-check.json
cmp _build/verification/demo/acceptance.json verification/acceptance-v7.json
python3 scripts/verify.py --suite bundle-switch --bundle-schema 7 --output _build/verification/bundle-switch
python3 scripts/verify.py --suite recovery --bundle-schema 6 --output _build/verification/recovery
python3 scripts/verify.py --suite recovery --bundle-schema 7 --output _build/verification/recovery-v7
for schema in {8..16}; do
  for suite in bundle-switch recovery; do
    python3 scripts/verify.py --suite "$suite" --bundle-schema "$schema" \
      --output "_build/verification/$suite-v$schema"
  done
done
# The runner may have fewer than four logical CPUs. Compare business
# results exactly and validate the measured CPU allowance separately.
python3 - <<'PY'
import json
from pathlib import Path

for schema in range(12, 17):
    for suite, archive in [("bundle-switch", "switch"), ("recovery", "recovery")]:
        current = json.loads(Path(f"_build/verification/{suite}-v{schema}/{suite}.json").read_text())
        original = json.loads(Path(f"verification/{archive}-v{schema}.json").read_text())
        for report in (current, original):
            assert 1 <= report.pop("logical_cpus_available") <= 4
        assert current == original, (suite, schema)
PY
echo "Acceptance checks passed for schemas 1 through 16."
