# Moon Vision Events

A MoonBit library for fixed cameras. Feed it timestamped detection boxes to count directed crossings, measure regional occupancy and keep gaps separate from empty observations. The engine takes detection records directly. Video decoding and model inference are optional adapters.

Moon Vision Events 0.4.0 supports bundle schemas 1–18. Schemas 11–18 add queue occupancy, slow crossings, camera width filters, departure time estimates, high-rate and opening crossings, and confirmation after a queued start. The package targets native MoonBit on Linux x86-64 with `moonc v1.0.0-rc3+59b6157b9`, GCC and OpenSSL development headers.

To verify the registry installation from the [release source](https://github.com/python123-ops/moon-vision-events/tree/v0.4.0), run `bash scripts/verify_consumer.sh --published`. The script runs the guide example and the standalone consumer against the downloaded module. Use `--packaged` with Python 3 to test the local ZIP before publication.

### Migrating to 0.4

Existing JSON configurations still work with `@engine.parse_bundle`. For direct MoonBit struct literals, add `queue: None` to `RegionRule`, `width_filter: None` to `Camera`, `width_rejected: 0` to `FrameResult` and `raw_contact_us: None` to `VisionEvent`. In schema 13, `@annotation.fit_width` proposes a filter from labelled tracks. Check its effect on a separate recording before enabling it. `FrameResult.width_rejected` counts discarded boxes in one frame, including repeated detections of the same vehicle.

In schema 14 the engine may refine the crossing time when a vehicle pauses on the line. When `event.raw_contact_us` is present it holds the measured contact, `event.pts_us` is the departure estimate and `event.confirmed_pts_us` identifies the confirmation frame. Older events omit the optional field. Use `@annotation.review_line` to compare the annotated line with nearby positions without changing the references used for scoring.

Schema 18 can confirm a steady departure earlier while keeping the measured crossing time. It also filters weak side entries near line endpoints. Use `@report.confirmation_delay_summary` with microsecond delays to get nearest-rank P50, P95 and maximum values. An empty sample returns null percentiles. The input array retains its original order.

For a deployment with a timing requirement, `@report.check_rollout(base, candidate, reports, max_p95_ms=1000)` checks each line of each clip separately and emits a version 2 rollout. Supply audits with confirmation traces. The CLI includes these automatically for schema 18 and on request with `audit ... --with-confirmations` for earlier schemas. Omitting the budget keeps the version 1 rollout.

Schema 17 can confirm a queued vehicle on a horizontal line using sustained motion after the measured crossing. Check confirmation latency on your own footage before switching. Use `@annotation.crossing_sources` to map references to source frame pairs. Given the same annotations and a validated single-line audit, `@report.review_misses` groups missed references by track and lists ambiguous contacts separately.

Schema 16 checks for a measured crossing between the first two frames of a continuous segment. Use `@evaluation.RegionAudit::coverage` after feeding the observed intervals to locate missing time at the beginning, within or at the end of a clip. The [consumer tests](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/examples/consumer/review/review_test.mbt) show how an additional source frame closes a gap.

## Install

Run the following inside a MoonBit module.

~~~sh
moon update
moon add python123-ops/moon-vision-events@0.4.0
~~~

For the test below, use this `moon.pkg`. Omit `for "test"` when importing the engine in application code.

~~~moonbit
import {
  "python123-ops/moon-vision-events/engine",
} for "test"
~~~

## Count a crossing

This example uses synthetic detections with schema 18 and a vertical line at the centre of a 128 × 100 image. Coordinates in a rule are fractions of the image dimensions. Bounding boxes use pixel coordinates. Keep the same model digest and increasing sequence numbers and media timestamps within a session.

~~~moonbit
///|
fn count() -> Int raise {
  let model = @engine.sha256_text("synthetic-detector")
  let config : Json = {
    "schema_version": 18,
    "model_sha256": model,
    "minimum_score": 0.1,
    "stable_frames": 2,
    "max_gap_us": 700000,
    "window_us": 1000000,
    "cameras": [{
      "id": "gate",
      "lines": [{ "id": 1, "start": [0.5, 0.2], "end": [0.5, 0.8] }],
      "regions": [],
    }],
  }
  let gate = @engine.Engine::new(@engine.parse_bundle(config.stringify()))
  let mut total = 0
  for i, x in [44.0, 52.0, 60.0, 68.0, 76.0, 84.0, 92.0] {
    let result = gate.apply({
      schema_version: 1,
      camera_id: "gate",
      session_id: "demo",
      seq: i + 1,
      pts_us: i.to_int64() * 100_000L,
      width: 128,
      height: 100,
      model_sha256: model,
      detections: [
        { xyxy: [x - 15.0, 25.0, x + 15.0, 55.0], score: 0.9, class_id: 1 },
      ],
    })
    total += result.events.length()
  }
  total
}

///|
test "one vehicle crosses the gate" {
  assert_eq(count(), 1)
}
~~~

Save the example as `gate_test.mbt` in the consuming package and run `moon test --target native`. The [standalone executable](https://github.com/python123-ops/moon-vision-events/tree/v0.4.0/examples/consumer) also checks the crossing time of 250,000 µs and the confirmation time of 400,000 µs.

## Packages

| Import suffix | Entry points |
| --- | --- |
| `engine` | `Engine::new`, `apply`, `interrupt`, `parse_bundle` and `parse_input` |
| `evaluation` | `evaluate`, `OccupancyEvaluator::parse` and `RegionAudit::parse` |
| `annotation` | `annotate` derives reference events and intervals. `diagnose` aligns sampled detections with source labels for frame-by-frame review. |
| `report` | `summarize` verifies and aggregates camera audit reports. `check_rollout(base, candidate, reports)` checks coverage and regression for each configured camera and line. |

Get the [release source](https://github.com/python123-ops/moon-vision-events/tree/v0.4.0) for the HTTP gateway, Docker Compose demo, Python video adapters, deployment checks and model evaluation reports. See the [license](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/LICENSE) and [third-party notices](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/THIRD_PARTY.md).
