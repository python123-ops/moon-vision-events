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
for schema in {1..18}; do
  python3 scripts/verify.py --bundle-schema "$schema" --output "_build/verification/v$schema"
done
python3 scripts/acceptance.py --check --output _build/verification/demo
pilot=_build/verification/demo/pilot
"$exe" audit "$pilot/v8.json" "$pilot/v9.json" "$pilot/pilot.ndjson" "$pilot/truth.json" \
  "$pilot/occupancy.json" --with-confirmations > "$pilot/traced.json"
"$exe" check-rollout --max-p95-ms 138 "$pilot/v8.json" "$pilot/v9.json" "$pilot/traced.json" > "$pilot/budget.json"
for limit in 0 -1 1.5 2147483648; do
  rc=0
  "$exe" check-rollout --max-p95-ms "$limit" "$pilot/v8.json" "$pilot/v9.json" "$pilot/traced.json" \
    > /dev/null 2>&1 || rc=$?
  test "$rc" -eq 2
done
rc=0
"$exe" check-rollout --max-p95-ms 138 "$pilot/v8.json" "$pilot/v9.json" "$pilot/audit.json" \
  > /dev/null 2>&1 || rc=$?
test "$rc" -eq 2
for limit in 900 1000; do
  rc=0
  "$exe" check-rollout --max-p95-ms "$limit" examples/departure-v17.json examples/departure-v18.json \
    verification/departure-audit-v18.json > "_build/verification/budget-$limit.json" || rc=$?
  if [ "$limit" -eq 900 ]; then test "$rc" -eq 3; else test "$rc" -eq 0; fi
done
python3 - <<'PY'
import json
from pathlib import Path

root = Path("_build/verification")
pilot = json.loads((root / "demo/pilot/budget.json").read_bytes())
assert pilot["cameras"][0]["lines"][0]["confirmation_delay_us"]["worst_p95"] == "137501"
strict, normal = [json.loads((root / f"budget-{n}.json").read_bytes()) for n in (900, 1000)]
assert [strict, normal] == json.loads(Path("verification/latency-v18.json").read_bytes())
assert not strict["passed"] and normal["passed"]
assert strict["cameras"][0]["failed_checks"] == ["confirmation_delay"]
line, = strict["cameras"][0]["failed_clips"][0]["failed_lines"]
delay = line["confirmation_delay_us"]
assert delay["baseline"]["p95"] == "1305910" and delay["candidate"]["p95"] == "933760"
PY
"$exe" summarize verification/entry-audit-v18.json > _build/verification/entry-summary.json
"$exe" summarize verification/settled-audit-v17.json > _build/verification/settled-summary.json
python3 - "$pilot" <<'PY'
import json
from pathlib import Path
import sys

frames = [
    {"frame_no": n, "targets": [{"track_id": 2, "xyxy": [15, y-20, 35, y]}]}
    for n, y in enumerate([35, 40, 45, 53, 58, 63], 1)
]
labels = {"camera_id": "gate", "session_id": "gap", "width": 100, "height": 100,
          "fps": 10, "line": [0.1, 0.5, 0.9], "region": [0.1, 0.5, 0.9, 0.8], "frames": frames}
(Path(sys.argv[1]) / "gap-tracks.json").write_text(json.dumps(labels))
PY
"$exe" review-misses "$pilot/gap-tracks.json" "$pilot/gap.json" > _build/verification/misses.json
rc=0
"$exe" review-misses "$pilot/gap-tracks.json" "$pilot/end.json" > /dev/null 2>&1 || rc=$?
test "$rc" -eq 2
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
entry = json.loads((root / "entry-summary.json").read_text())
assert entry["passed"] and entry["transitions"]["lost"] == 0
assert entry["baseline"]["fp"] == 2 and entry["candidate"]["fp"] == 1 and entry["candidate"]["tp"] == 16
settled = json.loads((root / "settled-summary.json").read_text())
assert settled["passed"] and settled["transitions"]["recovered"] == 2
assert settled["transitions"]["lost"] == 0 and settled["candidate"]["tp"] == 18
review = json.loads((root / "misses.json").read_text())
assert review["missing_count"] == 1 and review["ambiguous_count"] == 0
event, = review["tracks"][0]["events"]
assert (event["pts_us"], event["first_frame"], event["last_frame"]) == ("262500", 3, 4)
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
for schema in {8..18}; do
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

for schema in range(12, 19):
    for suite, archive in [("bundle-switch", "switch"), ("recovery", "recovery")]:
        current = json.loads(Path(f"_build/verification/{suite}-v{schema}/{suite}.json").read_text())
        original = json.loads(Path(f"verification/{archive}-v{schema}.json").read_text())
        for report in (current, original):
            assert 1 <= report.pop("logical_cpus_available") <= 4
        assert current == original, (suite, schema)
PY
echo "Acceptance checks passed for schemas 1 through 18."
