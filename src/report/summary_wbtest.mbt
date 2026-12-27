///|
fn fixture(
  camera~ : String = "gate",
  session~ : String = "one",
  start~ : Int64 = 0L,
  span~ : Int64 = 100L,
  observed? : Int64,
  missed~ : Int64 = 0L,
  truth~ : Bool = false,
  predict~ : Bool = false,
) -> Json raise {
  let event : @evaluation.ReferenceEvent = {
    camera_id: camera,
    session_id: session,
    rule_id: 1,
    direction: "left_to_right",
    pts_us: start,
  }
  let labels = if truth { [event] } else { [] }
  let before = @evaluation.evaluate(labels, labels)
  let after = @evaluation.evaluate(labels, if predict { [event] } else { [] })
  let observed = observed.unwrap_or(span)
  let zero = if observed == 0L { None } else { Some(0.0) }
  let baseline : @evaluation.OccupancyScore = {
    labelled_us: span,
    observed_us: observed,
    false_positive_us: 0,
    false_negative_us: 0,
    observed_windows: if observed > 0L {
      1
    } else {
      0
    },
    coverage_fraction: observed.to_double() / span.to_double(),
    error_fraction: zero,
    window_mae: zero,
  }
  let error = zero.map(_ => missed.to_double() / observed.to_double())
  let candidate = {
    ..baseline,
    false_negative_us: missed,
    error_fraction: error,
    window_mae: error,
  }
  let failures = occupancy_failures(baseline, candidate)
  let region : Json = {
    "region_id": 1,
    "baseline": baseline,
    "candidate": candidate,
    "failed_checks": failures,
    "passed": failures.is_empty(),
  }
  let area : Json = {
    "camera_id": camera,
    "session_id": session,
    "start_us": start,
    "end_us": start + span,
    "recording_fingerprint": @engine.sha256_text(
      "\{camera}/\{session}/\{start}",
    ),
    "minimum_coverage_fraction": 0.99,
    "maximum_error_fraction": 0.1,
    "maximum_window_mae": 0.1,
    "max_metric_regression": 0.02,
    "regions": [region],
    "passed": failures.is_empty(),
  }
  let regression = truth && !predict
  {
    "kind": "camera.audit",
    "schema_version": 1,
    "frames": 3,
    "baseline_bundle_id": @engine.sha256_text("base"),
    "candidate_bundle_id": @engine.sha256_text("candidate"),
    "data_fingerprint": @engine.sha256_text("labels"),
    "event_tolerance_us": 500000,
    "minimum_f1": 0.9,
    "maximum_count_wape": 0.1,
    "max_metric_regression": 0.02,
    "passed": truth == predict && failures.is_empty(),
    "negative_control": !truth,
    "absolute_limits_met": truth == predict,
    "crossings_passed": truth == predict,
    "overall_regression": regression,
    "regressed_scenes": if regression {
      ["\{camera}/\{session}"]
    } else {
      []
    },
    "baseline": before,
    "candidate": after,
    "occupancy": area,
  }
}

///|
fn rejected(items : Array[String]) -> Bool {
  try {
    ignore(summarize(items))
    false
  } catch {
    @engine.Invalid(_) => true
    _ => false
  }
}

///|
test "mixed camera pass counts, errors and directional event totals" {
  let a = fixture(truth=true, predict=true).stringify()
  let b = fixture(start=100, span=300, missed=15).stringify()
  let c = fixture(camera="ent", truth=true).stringify()
  let d = fixture(camera="ent", session="two", predict=true).stringify()
  let result = summarize([a, b, c, d])
  assert_true(
    result
    is {
      "kind": "camera.summary",
      "passed": false,
      "total": 4,
      "passed_count": 1,
      "crossings_passed": 2,
      "occupancy_passed": 3,
      "negative_controls": 2,
      "crossing_regressions": 1,
      "baseline": { "tp": 2, "fp": 0, "fn_count": 0, "f1": 1, .. },
      "candidate": {
        "tp": 1,
        "fp": 1,
        "fn_count": 1,
        "f1": 0.5,
        "count_wape": 1,
        ..
      },
      "cameras": [
        { "camera_id": "ent", "total": 2, "passed_count": 0, .. },
        {
          "camera_id": "gate",
          "total": 2,
          "passed_count": 1,
          "regions": [
            {
              "observed_us": "400",
              "false_negative_us": "15",
              "error_fraction": 0.0375,
              "failed_checks": { "missed_time_regression": 1, .. },
              ..
            },
          ],
          ..
        },
      ],
      ..
    },
  )
  assert_eq(result.stringify(), summarize([d, c, b, a]).stringify())
}

///|
test "negative controls distinguish empty truth from unobserved regions" {
  let good = fixture().stringify()
  let bad = fixture(predict=true).stringify()
  assert_true(
    summarize([good])
    is {
      "passed": true,
      "candidate": { "f1": Null, "count_wape": Null, .. },
      ..
    },
  )
  assert_true(
    summarize([bad])
    is { "passed": false, "candidate": { "fp": 1, "count_wape": Null, .. }, .. },
  )
  assert_true(
    summarize([fixture(observed=0).stringify()])
    is {
      "passed": false,
      "occupancy_passed": 0,
      "cameras": [
        {
          "regions": [{ "error_fraction": Null, "coverage_fraction": 0, .. }],
          ..
        },
      ],
      ..
    },
  )
}

///|
test "one session can be split into adjacent but never overlapping scopes" {
  let clip = fixture(start=100).stringify()
  assert_true(rejected([clip, clip]))
  assert_true(rejected([clip, fixture(start=99).stringify()]))
  assert_true(rejected([clip, fixture(start=199).stringify()]))
  let next = fixture(start=200)
  assert_true(
    summarize([next.stringify(), clip]) is { "passed": true, "total": 2, .. },
  )
  guard next is Object(fields) else { fail("invalid fixture") }
  fields["candidate_bundle_id"] = @json.to_json(@engine.sha256_text("changed"))
  assert_true(rejected([clip, next.stringify()]))
}

///|
test "reject changed policy, invalid schemas, contradictions and missing reports" {
  assert_true(rejected([]))
  assert_true(rejected(Array::make(257, "{}")))
  assert_true(rejected(["not-json"]))
  let edits : Array[(String, Json)] = [
    ("kind", "camera.summary"),
    ("schema_version", 2),
    ("frames", 0),
    ("event_tolerance_us", 0),
    ("minimum_f1", 0.89),
    ("max_metric_regression", 0.05),
    ("passed", false),
    ("negative_control", false),
    ("crossings_passed", false),
    ("absolute_limits_met", false),
    ("overall_regression", true),
    ("data_fingerprint", "bad"),
  ]
  for edit in edits {
    guard fixture() is Object(fields) else { fail("invalid fixture") }
    fields[edit.0] = edit.1
    assert_true(rejected([Json::object(fields).stringify()]), msg=edit.0)
  }
}

///|
test "recompute occupancy verdicts and crossing scores before counting" {
  let sample = fixture(truth=true, predict=true)
  guard sample
    is {
      "candidate": { "score": Object(metrics), .. },
      "occupancy": { "regions": Array(regions), .. },
      ..
    } else {
    fail("invalid fixture")
  }
  metrics["tp"] = 3
  assert_true(rejected([sample.stringify()]))
  metrics["tp"] = 1
  assert_false(rejected([sample.stringify()]))
  regions.push(regions[0])
  assert_true(rejected([sample.stringify()]))
  ignore(regions.pop())
  guard regions[0] is { "candidate": Object(score), .. } else {
    fail("invalid fixture")
  }
  score["observed_us"] = "101"
  assert_true(rejected([sample.stringify()]))
  score["observed_us"] = "100"
  score["window_mae"] = 0.75
  assert_true(rejected([sample.stringify()]))
}
