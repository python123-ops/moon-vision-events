///|
test "calibration requires both states and protects a short empty period" {
  let before = occupancy_score_fixture()
  let after = { ..before, false_positive_us: 2L, error_fraction: Some(0.002), }
  let missed = { ..before, false_positive_us: 0L, false_negative_us: 100L, }
  assert_true(selection_failures(missed, after, 900L, 100L).is_empty())
  assert_eq(selection_failures(missed, after, 901L, 99L), [
    "empty_time_regression",
  ])
  assert_true(
    selection_failures(before, after, 0L, 1000L).contains(
      "no_occupied_observations",
    ),
  )
  assert_true(
    selection_failures(before, after, 1000L, 0L).contains(
      "no_empty_observations",
    ),
  )
  assert_eq(selection_failures(before, before, 500L, 500L), [
    "no_error_reduction",
  ])
}

///|
test "calibration leaves untargeted regions and other cameras unchanged" {
  let region : @engine.RegionRule = {
    id: 1,
    vertices: [[0, 0], [1, 0], [1, 1], [0, 1]],
    queue: None,
    motion: Some({ min_displacement: 0.05, hold_ms: 500, zones_xyxy: None, }),
  }
  let gate : @engine.Camera = {
    id: "gate",
    lines: [],
    width_filter: None,
    regions: [region, { ..region, id: 2, }],
  }
  let base : @engine.Bundle = {
    schema_version: 10,
    model_sha256: @engine.sha256_text("fixture"),
    minimum_score: 0.1,
    stable_frames: 2,
    max_gap_us: 500_000L,
    window_us: 1_000_000L,
    cameras: [gate, { ..gate, id: "other", }],
  }
  let original_id = base.id()
  let changed = presence_bundle(base, "gate", [1])
  assert_true(changed.id() != original_id)
  assert_true(changed.cameras[0].regions[0].motion is None)
  assert_eq(changed.cameras[0].regions[1].to_json(), gate.regions[1].to_json())
  assert_eq(changed.cameras[1].to_json(), base.cameras[1].to_json())
  assert_eq(base.id(), original_id)
  assert_eq(presence_bundle(base, "gate", []).id(), original_id)
  for ids in [[0], [1, 1], [3]] {
    try presence_bundle(base, "gate", ids) catch {
      @engine.Invalid(_) => ()
      err => raise err
    } noraise {
      _ => fail("invalid calibration request")
    }
  }
}
