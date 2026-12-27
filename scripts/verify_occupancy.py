"""Compare occupancy rules on exactly the same three Urban1 detection streams."""

import argparse
import tempfile
from pathlib import Path

import gram
import gram_live as live


SHARED = ("recording_sha256", "data_fingerprint", "frames", "gap_count", "confirmation_delay_us",
          "crossings", "crossing_limits_met")


def compare(baseline, candidate):
    if (baseline["bundle_schema"], candidate["bundle_schema"]) not in ((7, 8), (8, 9)):
        raise ValueError("expected schemas 7 and 8 or 8 and 9")
    if {k: v for k, v in baseline.items() if k not in ("results", "bundle_schema")} != {
            k: v for k, v in candidate.items() if k not in ("results", "bundle_schema")}:
        raise ValueError("recording conditions or evaluation limits differ")
    rows = {}
    for mode in live.sampling_modes(True):
        a, b = (r["results"][mode] for r in (baseline, candidate))
        if (any(a[key] != b[key] for key in SHARED)
                or any(a["occupancy"][key] != b["occupancy"][key] for key in ("labelled_us", "observed_us"))):
            raise ValueError(f"{mode}: input, observed durations, or crossing results changed")
        row = {key: a[key] for key in SHARED}
        for source, result in ((baseline, a), (candidate, b)):
            version = f"v{source['bundle_schema']}"
            row[version] = {key: result[key] for key in ("occupancy_limits_met", "failed_occupancy_metrics")}
            row[version]["occupancy"] = result["occupancy"]
            row[version]["manual_box_error_fraction"] = result["manual_boxes"]["occupancy"]["error_fraction"]
        rows[mode] = row
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--labels", type=Path, default=Path("_build/data/gram-labels.zip"))
    parser.add_argument("--reuse-recordings", type=Path, required=True)
    parser.add_argument("--detector", required=True, choices=gram.DETECTOR_NAMES)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--motion-rule", type=Path, default=Path("examples/urban1-motion.json"))
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--candidate-schema", type=int, choices=(8, 9), default=8)
    parser.add_argument("--output", type=Path, required=True)
    parser.set_defaults(queue_aware=True, fps=12.5, threads=1)
    args = parser.parse_args()
    if live.sha256(args.labels) != gram.DATASET_SHA256:
        parser.error("GRAM-RTM development kit checksum mismatch")
    digest = live.sha256(args.model)
    motion = live.read_motion_rule(args.motion_rule)
    reports = []
    versions = (args.candidate_schema - 1, args.candidate_schema)
    for schema in versions:
        bundle = live.urban_bundle(digest, motion, schema=schema)
        with tempfile.TemporaryDirectory() as tmp:
            report = live.evaluate_streams(args, Path(tmp), bundle)
        live.apply_occupancy_limits(report)
        reports.append(report)
    before, after = reports
    result = {k: v for k, v in after.items() if k not in ("results", "bundle_schema")}
    result.update(model_sha256=digest, baseline_schema=versions[0], candidate_schema=versions[1],
                  selected_mode="queue", target_fps=args.fps, cpu_threads=args.threads,
                  results=compare(before, after))
    status = live.replay_status(after, True)
    result["passed"] = status == 0
    args.output.parent.mkdir(parents=True, exist_ok=True)
    gram.write_json(args.output, result)
    for mode, row in result["results"].items():
        print(mode, "crossings", row["crossing_limits_met"], "occupancy", row[f"v{versions[1]}"]["occupancy_limits_met"],
              "error", *(row[f"v{v}"]["occupancy"]["error_fraction"] for v in versions))
    return status


if __name__ == "__main__":
    raise SystemExit(main())
