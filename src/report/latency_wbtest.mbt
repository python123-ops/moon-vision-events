///|
fn timing_fixture(
  keys : Array[Int32],
  delays : Array[Int64],
  session~ : String = "one",
  tied~ : Bool = false,
) -> Json raise {
  let row = fixture(
    truth=!keys.is_empty(),
    predict=!keys.is_empty(),
    span=90_000_000L,
    session~,
  )
  guard row is Object(fields) else { fail("expected object") }
  let events : Array[@evaluation.ReferenceEvent] = keys.mapi((i, id) => {
    camera_id: "gate",
    session_id: session,
    rule_id: id,
    direction: "left_to_right",
    pts_us: if tied {
      0L
    } else {
      i.to_int64() * 1_000_000L
    },
  })
  let timings : Array[Confirmation] = events.mapi((i, e) => {
    rule_id: e.rule_id,
    direction: e.direction,
    pts_us: e.pts_us,
    confirmed_pts_us: e.pts_us + delays[i],
  })
  for side in ["baseline", "candidate"] {
    fields[side] = @json.to_json(@evaluation.evaluate(events, events))
    fields[side + "_confirmation_delay_us"] = confirmation_delay_summary(delays)
  }
  fields["confirmation_trace"] = { "baseline": timings, "candidate": timings }
  row
}

///|
test "nearest rank does not reorder evidence or pool clips" {
  let delays = Array::make(20, 20_000L)
  delays[0] = 900_000L
  assert_true(
    confirmation_delay_summary(delays)
    is { "samples": 20, "p50": "20000", "p95": "20000", "max": "900000", .. },
  )
  assert_eq(delays[0], 900_000L)
  let (a, b) = rollout_pair()
  let day = bind_audit(a, b, timing_fixture(Array::make(20, 1), delays))
  let night = bind_audit(a, b, timing_fixture([1], [20_001L], session="night"))
  let idle = bind_audit(a, b, timing_fixture([], [], session="idle"))
  let r = check_rollout(a, b, [day, idle, night], max_p95_ms=20)
  assert_true(r == check_rollout(a, b, [idle, night, day], max_p95_ms=20))
  assert_true(
    r
    is {
      "schema_version": 2,
      "max_p95_ms": 20,
      "passed": false,
      "cameras": [
        {
          "lines": [
            {
              "confirmation_delay_us": {
                "measured_clips": 2,
                "exceeded_clips": 1,
                "worst_p95": "20001",
                ..
              },
              ..
            },
          ],
          "failed_clips": [{ "session_id": "night", .. }],
          ..
        },
      ],
      ..
    },
  )
  assert_true(
    check_rollout(a, b, [idle, day], max_p95_ms=20) is { "passed": true, .. },
  )
}

///|
test "a quiet line cannot hide behind faster crossings on the same camera" {
  let (a, b) = rollout_pair(lines=[2, 1])
  let ids = Array::make(21, 1)
  ids[20] = 2
  let delays = Array::make(21, 100_000L)
  delays[20] = 800_000L
  let row = bind_audit(a, b, timing_fixture(ids, delays))
  assert_true(
    check_rollout(a, b, [row]) is { "schema_version": 1, "passed": true, .. },
  )
  assert_true(
    check_rollout(a, b, [row], max_p95_ms=800) is { "passed": true, .. },
  )
  assert_true(
    check_rollout(a, b, [row], max_p95_ms=799)
    is {
      "decision": "review",
      "cameras": [
        {
          "failed_checks": ["confirmation_delay"],
          "failed_clips": [
            {
              "crossings_passed": true,
              "occupancy_passed": true,
              "failed_lines": [
                {
                  "rule_id": 2,
                  "confirmation_delay_us": {
                    "over_limit": 1,
                    "slowest": [
                      {
                        "pts_us": "20000000",
                        "confirmed_pts_us": "20800000",
                        ..
                      },
                    ],
                    ..
                  },
                  ..
                },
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
}

///|
test "coincident crossings retain multiplicity and report the five longest waits" {
  let (a, b) = rollout_pair()
  let delays = [10_000L, 20_000L, 30_000L, 40_000L, 50_000L, 60_000L, 70_000L]
  let row = bind_audit(
    a,
    b,
    timing_fixture(Array::make(7, 1), delays, tied=true),
  )
  let report = check_rollout(a, b, [row], max_p95_ms=5)
  assert_true(
    report
    is {
      "cameras": [
        {
          "failed_clips": [
            {
              "failed_lines": [
                {
                  "confirmation_delay_us": {
                    "over_limit": 7,
                    "slowest": [
                      { "confirmed_pts_us": "70000", .. },
                      _,
                      _,
                      _,
                      { "confirmed_pts_us": "30000", .. },
                    ],
                    ..
                  },
                  ..
                },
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
}

///|
test "budget requires evidence and a positive number of milliseconds" {
  let (a, b) = rollout_pair()
  let old = bind_audit(a, b, fixture(truth=true, predict=true))
  let traced = bind_audit(a, b, timing_fixture([1], [10L]))
  for pair in [(old, 100), (traced, 0), (traced, -1)] {
    try check_rollout(a, b, [pair.0], max_p95_ms=pair.1) catch {
      @engine.Invalid(_) => ()
      err => raise err
    } noraise {
      _ => fail("missing trace or invalid budget accepted")
    }
  }
}

///|
test "reject invalid confirmation clocks, missing samples and contradictory summaries" {
  for delays in [[0L, -1L], [0L, 90_000_000L], [2_000_000L, 0L]] {
    assert_true(rejected([timing_fixture([1, 1], delays).stringify()]))
  }
  for side in ["candidate", "baseline"] {
    let row = timing_fixture([1, 1], [1L, 3L])
    guard row is Object(fields) && fields["confirmation_trace"] is Object(trace) else {
      fail("expected trace")
    }
    let original = trace[side]
    trace[side] = []
    assert_true(rejected([row.stringify()]))
    trace[side] = original
    fields[side + "_confirmation_delay_us"] = confirmation_delay_summary([
      3L, 4L,
    ])
    assert_true(rejected([row.stringify()]))
  }
  let row = timing_fixture([1, 1], [1L, 3L])
  guard row
    is { "confirmation_trace": { "candidate": [Object(first), ..], .. }, .. } else {
    fail("expected first crossing")
  }
  first["direction"] = "right_to_left"
  assert_true(rejected([row.stringify()]))
}
