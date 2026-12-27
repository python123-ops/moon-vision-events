///|
fn labelled_bundle() -> @engine.Bundle {
  {
    schema_version: 3,
    model_sha256: @engine.sha256_text("fixture"),
    minimum_score: 0.1,
    stable_frames: 2,
    max_gap_us: 800_000L,
    window_us: 1_000_000L,
    cameras: [
      {
        id: "gate",
        lines: [],
        width_filter: None,
        regions: [
          {
            id: 1,
            vertices: [[0.2, 0.2], [0.8, 0.2], [0.8, 0.8]],
            motion: None,
            queue: None,
          },
        ],
      },
    ],
  }
}

///|
fn slice(
  window : Int64,
  duration : Int64,
  occupied : Bool,
) -> @engine.Occupancy {
  let count = if occupied { 1 } else { 0 }
  {
    bundle_id: "fixture",
    camera_id: "gate",
    session_id: "clip",
    segment_first_seq: 1,
    region_id: 1,
    window_start_us: window,
    window_us: 1_000_000L,
    observed_us: duration,
    occupied_us: duration * count.to_int64(),
    vehicle_us: duration * count.to_int64(),
    peak: count,
  }
}

///|
test "score the intersection of labelled and observed time across windows" {
  let labels =
    #|[
    #|  {"camera_id":"gate","session_id":"clip","region_id":1,"start_us":0,"end_us":800000,"occupied":false},
    #|  {"camera_id":"gate","session_id":"clip","region_id":1,"start_us":"800000","end_us":1200000,"occupied":true},
    #|  {"camera_id":"gate","session_id":"clip","region_id":1,"start_us":1400000,"end_us":1800000,"occupied":false}
    #|]
  let evaluator = OccupancyEvaluator::parse(labels, labelled_bundle())
  assert_eq(evaluator.score().window_mae, None)
  assert_eq(evaluator.score().error_fraction, None)
  // A frame at 1.1 s closes the first window and starts the next one.
  evaluator.observe(slice(0L, 400_000L, true), 1_100_000L)
  evaluator.observe(slice(1_000_000L, 100_000L, true), 1_100_000L)
  evaluator.observe(slice(1_000_000L, 500_000L, false), 1_600_000L)
  let result = evaluator.score()
  assert_eq(result.labelled_us, 1_600_000L)
  assert_eq(result.observed_us, 800_000L)
  assert_eq(evaluator.observed_states(), (400_000L, 400_000L))
  assert_eq(result.false_positive_us, 200_000L)
  assert_eq(result.false_negative_us, 100_000L)
  assert_eq(result.coverage_fraction, 0.5)
  assert_eq(result.error_fraction, Some(0.375))
  assert_eq(result.observed_windows, 2)
  assert_eq(result.window_mae, Some(0.375))
  assert_eq(evaluator.score().observed_windows, 2)
}

///|
test "missing intervals stay uncovered and opposite errors can cancel within a window" {
  let labels =
    #|[
    #|  {"camera_id":"gate","session_id":"clip","region_id":1,"start_us":0,"end_us":500000,"occupied":false},
    #|  {"camera_id":"gate","session_id":"clip","region_id":1,"start_us":500000,"end_us":1000000,"occupied":true}
    #|]
  let evaluator = OccupancyEvaluator::parse(labels, labelled_bundle())
  evaluator.observe(slice(0L, 100_000L, true), 100_000L)
  evaluator.observe(slice(0L, 100_000L, false), 900_000L)
  let result = evaluator.score()
  assert_eq(result.coverage_fraction, 0.2)
  assert_eq(result.error_fraction, Some(1.0))
  assert_eq(result.window_mae, Some(0.0))
  try evaluator.observe(slice(0L, 100_000L, false), 900_000L) catch {
    @engine.Invalid(_) => ()
  } noraise {
    _ => fail("repeated observation was double counted")
  }
}

///|
test "reject ambiguous labels and unknown regions" {
  let label =
    #|{"camera_id":"gate","session_id":"clip","region_id":1,"start_us":0,"end_us":100000,"occupied":true}
  let unknown =
    #|{"camera_id":"gate","session_id":"clip","region_id":2,"start_us":0,"end_us":100000,"occupied":true}
  for input in ["[]", "[\{label},\{label}]", "[\{unknown}]"] {
    try OccupancyEvaluator::parse(input, labelled_bundle()) catch {
      @engine.Invalid(_) => ()
      error => raise error
    } noraise {
      _ => fail("invalid labels were accepted")
    }
  }
}

///|
test "report retains opposite errors even when the window ratio is exact" {
  let labels =
    #|[
    #|  {"camera_id":"gate","session_id":"clip","region_id":1,"start_us":0,"end_us":500000,"occupied":false},
    #|  {"camera_id":"gate","session_id":"clip","region_id":1,"start_us":500000,"end_us":1000000,"occupied":true}
    #|]
  let evaluator = OccupancyEvaluator::parse(labels, labelled_bundle())
  assert_true(
    evaluator.report()
    is {
      "worst_false_positive_windows": [],
      "worst_false_negative_windows": [],
      ..
    },
  )
  evaluator.observe(slice(0L, 100_000L, true), 100_000L)
  let earlier = evaluator.report()
  evaluator.observe(slice(0L, 100_000L, false), 900_000L)
  assert_true(
    earlier
    is {
      "worst_false_positive_windows": [{ "observed_us": "100000", .. }],
      "worst_false_negative_windows": [],
      ..
    },
  )
  assert_true(
    evaluator.report()
    is {
      "worst_false_positive_windows": [
        {
          "camera_id": "gate",
          "session_id": "clip",
          "region_id": 1,
          "window_start_us": "0",
          "window_us": "1000000",
          "observed_us": "200000",
          "false_positive_us": "100000",
          "false_negative_us": "100000",
          ..
        },
      ],
      "worst_false_negative_windows": [{ "false_negative_us": "100000", .. }],
      ..
    },
  )
  assert_eq(evaluator.score().window_mae, Some(0.0))
}

///|
test "diagnostics are bounded and rank completed and open windows by duration then time" {
  let labels =
    #|[{"camera_id":"gate","session_id":"clip","region_id":1,"start_us":0,"end_us":8000000,"occupied":false}]
  let evaluator = OccupancyEvaluator::parse(labels, labelled_bundle())
  for i, duration in [1L, 2L, 3L, 4L, 5L, 3L, 6L, 3L] {
    let start = i.to_int64() * 1_000_000L
    evaluator.observe(
      slice(start, duration * 100_000L, true),
      start + 1_000_000L,
    )
    ignore(evaluator.report())
  }
  assert_true(
    evaluator.report()
    is {
      "worst_false_positive_windows": [
        { "window_start_us": "6000000", .. },
        { "window_start_us": "4000000", .. },
        { "window_start_us": "3000000", .. },
        { "window_start_us": "2000000", .. },
        { "window_start_us": "5000000", .. },
      ],
      "worst_false_negative_windows": [],
      ..
    },
  )
  assert_eq(evaluator.score().observed_windows, 8)
  assert_eq(evaluator.score().false_positive_us, 2_700_000L)
  assert_eq(evaluator.report().stringify(), evaluator.report().stringify())
}
