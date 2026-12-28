///|
fn rollout_pair(
  ids~ : Array[String] = ["gate"],
  lines~ : Array[Int32] = [1],
  region~ : Int32 = 1,
  version~ : Int32 = 9,
) -> (@engine.Bundle, @engine.Bundle) {
  let cameras : Array[@engine.Camera] = ids.map(id => {
    id,
    lines: lines.map(key => {
      id: key,
      start: [0.1, 0.1 * key.to_double()],
      end: [0.8, 0.1 * key.to_double()],
    }),
    regions: [
      {
        id: region,
        vertices: [[0.1, 0.1], [0.9, 0.1], [0.9, 0.9], [0.1, 0.9]],
        motion: None,
        queue: None,
      },
    ],
    width_filter: None,
  })
  let base : @engine.Bundle = {
    schema_version: 8,
    model_sha256: @engine.sha256_text("model"),
    minimum_score: 0.1,
    stable_frames: 2,
    max_gap_us: 800000,
    window_us: 10000000,
    cameras,
  }
  (base, { ..base, schema_version: version, })
}

///|
fn bind_audit(
  base : @engine.Bundle,
  next : @engine.Bundle,
  row : Json,
) -> String raise {
  guard row is Object(fields) else { fail("expected audit") }
  fields["baseline_bundle_id"] = Json::string(base.id())
  fields["candidate_bundle_id"] = Json::string(next.id())
  row.stringify()
}

///|
fn invalid_rollout(
  base : @engine.Bundle,
  next : @engine.Bundle,
  rows : Array[String],
) -> Bool {
  try {
    ignore(check_rollout(base, next, rows))
    false
  } catch {
    @engine.Invalid(_) => true
    _ => false
  }
}

///|
test "rollout requires a positive reference for each camera and line" {
  let (a, b) = rollout_pair(ids=["gate", "east"])
  let gate = bind_audit(a, b, fixture(truth=true, predict=true))
  let east = bind_audit(a, b, fixture(camera="east", truth=true, predict=true))
  let empty = bind_audit(a, b, fixture(camera="east", session="two"))
  assert_true(
    check_rollout(a, b, [gate])
    is {
      "decision": "review",
      "ready_cameras": 1,
      "cameras": [
        {
          "camera_id": "east",
          "failed_checks": ["missing_audit", "untested_line"],
          ..
        },
        ..,
      ],
      ..
    },
  )
  assert_true(
    check_rollout(a, b, [gate, empty])
    is { "cameras": [{ "failed_checks": ["untested_line"], .. }, ..], .. },
  )
  let result = check_rollout(a, b, [empty, gate, east])
  assert_true(result is { "decision": "ready", "ready_cameras": 2, .. })
  assert_true(result == check_rollout(a, b, [east, empty, gate]))
  assert_true(invalid_rollout(a, b, [gate, east, gate]))
  assert_true(invalid_rollout(b, a, [gate]))
  assert_true(invalid_rollout(a, a, [gate]))
  let (single, _) = rollout_pair()
  assert_true(invalid_rollout(single, b, [gate]))
  let (_, changed) = rollout_pair(ids=["east", "gate"], lines=[2])
  assert_true(invalid_rollout(a, changed, [bind_audit(a, changed, fixture())]))
}

///|
test "rollout rejects unconfigured evidence and checks the width policy" {
  for
    pair in [
      rollout_pair(lines=[2]),
      rollout_pair(region=2),
      rollout_pair(ids=["east"]),
    ] {
    let (a, b) = pair
    assert_true(
      invalid_rollout(a, b, [
        bind_audit(a, b, fixture(truth=true, predict=true)),
      ]),
    )
  }
  let (a, b) = rollout_pair(version=15)
  let row = fixture(truth=true, predict=true)
  assert_true(invalid_rollout(a, b, [bind_audit(a, b, row)]))
  guard row is Object(fields) else { fail("expected object") }
  fields["width_filters"] = { "baseline": null, "candidate": null }
  fields["width_rejected"] = { "baseline": "0", "candidate": "0" }
  assert_true(
    check_rollout(a, b, [bind_audit(a, b, row)]) is { "passed": true, .. },
  )
}

///|
test "one missed crossing on a quiet lane cannot hide behind 60 matches" {
  let (a, b) = rollout_pair(lines=[2, 1])
  let row = fixture(truth=true, predict=true, span=61_000_000)
  guard row is Object(fields) else { fail("expected object") }
  let events : Array[@evaluation.ReferenceEvent] = Array::makei(61, i => {
    camera_id: "gate",
    session_id: "one",
    rule_id: if i == 60 {
      2
    } else {
      1
    },
    direction: "left_to_right",
    pts_us: i.to_int64() * 1_000_000L,
  })
  fields["baseline"] = @json.to_json(@evaluation.evaluate(events, events))
  fields["candidate"] = @json.to_json(
    @evaluation.evaluate(events, events.filter(e => e.rule_id == 1)),
  )
  let rows = [bind_audit(a, b, row)]
  assert_true(summarize(rows) is { "passed": true, .. })
  assert_true(
    check_rollout(a, b, rows)
    is {
      "decision": "review",
      "cameras": [
        {
          "failed_checks": ["line_limits", "line_regression"],
          "failed_clips": [
            {
              "session_id": "one",
              "crossings_passed": true,
              "failed_regions": [],
              "failed_lines": [
                {
                  "rule_id": 2,
                  "absolute_limits_met": false,
                  "regression": true,
                  "baseline": { "tp": 1, .. },
                  "candidate": { "fn_count": 1, .. },
                  ..
                },
              ],
              ..
            },
          ],
          "lines": [
            { "references": 60, .. },
            { "rule_id": 2, "fn_count": 1, .. },
          ],
          ..
        },
      ],
      ..
    },
  )
}

///|
test "a failing occupancy clip or a false alarm still blocks a rollout" {
  let (a, b) = rollout_pair()
  let positive = bind_audit(a, b, fixture(truth=true, predict=true))
  let areas = bind_audit(a, b, fixture(session="area", missed=20))
  let extra = bind_audit(a, b, fixture(session="extra", predict=true))
  assert_true(
    check_rollout(a, b, [positive, areas])
    is { "cameras": [{ "failed_checks": ["occupancy_limits"], .. }], .. },
  )
  assert_true(
    check_rollout(a, b, [positive, extra])
    is {
      "decision": "review",
      "cameras": [{ "lines": [{ "fp": 1, .. }], .. }],
      ..
    },
  )
}

///|
test "rollout ties failed regions to the exact media span in deterministic order" {
  let (a, b) = rollout_pair()
  let start = bind_audit(a, b, fixture(truth=true, predict=true))
  let early = bind_audit(a, b, fixture(start=100, span=300, observed=240))
  let late = bind_audit(a, b, fixture(start=400, span=100, observed=0))
  let report = check_rollout(a, b, [late, start, early])
  assert_true(report == check_rollout(a, b, [early, late, start]))
  assert_true(
    report
    is {
      "cameras": [
        {
          "failed_clips": [
            {
              "session_id": "one",
              "start_us": "100",
              "end_us": "400",
              "failed_lines": [],
              "failed_regions": [
                {
                  "region_id": 1,
                  "unobserved_us": "60",
                  "coverage_fraction": 0.8,
                  ..
                },
              ],
              ..
            },
            {
              "start_us": "400",
              "failed_regions": [
                { "unobserved_us": "100", "error_fraction": Null, .. },
              ],
              ..
            },
          ],
          ..
        },
      ],
      ..
    },
  )
  assert_true(
    check_rollout(a, b, [start])
    is { "cameras": [{ "failed_clips": [], .. }], .. },
  )
}
