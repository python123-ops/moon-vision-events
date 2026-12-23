///|
fn motion_fixture(zones~ : Array[Array[Double]]? = None) -> MotionRule {
  { min_displacement: 0.04, hold_ms: 200, zones_xyxy: zones, }
}

///|
fn motion_bundle(rule : MotionRule) -> Bundle {
  let config = test_bundle()
  let gate = config.cameras[0]
  let area = gate.regions[0]
  let regions = [{ ..area, motion: Some(rule), }, { ..area, id: 2, }]
  { ..config, schema_version: 4, cameras: [{ ..gate, regions, }], }
}

///|
test "v4 preserves the bundle and rejects motion under historical schemas" {
  let config = motion_bundle(motion_fixture(zones=Some([[0.2, 0.2, 0.5, 0.8]])))
  let decoded = parse_bundle(config.to_json().stringify())
  assert_eq(decoded.id(), config.id())
  assert_true(config.id() != motion_bundle(motion_fixture()).id())
  for version in [1, 2, 3] {
    try Engine::new({ ..config, schema_version: version, }) catch {
      Invalid(_) => ()
      error => raise error
    } noraise {
      _ => fail("motion requires schema 4")
    }
  }
}

///|
test "motion rejects invalid thresholds, durations and zone geometry" {
  let rule = motion_fixture()
  for
    invalid in [
      { ..rule, min_displacement: 0.0, },
      { ..rule, min_displacement: 1.1, },
      { ..rule, hold_ms: 0, },
      { ..rule, hold_ms: 3_600_001, },
      motion_fixture(zones=Some([])),
      motion_fixture(zones=Some([[0.3, 0.1, 0.3, 0.8]])),
      motion_fixture(zones=Some([[0.3, 0.8, 0.7, 0.1]])),
      motion_fixture(zones=Some([[0.3, 0.1, 1.1, 0.8]])),
      motion_fixture(zones=Some([[0.3, 0.1, 0.7]])),
      motion_fixture(zones=Some(Array::make(17, [0.0, 0.0, 0.5, 0.5]))),
    ] {
    try motion_bundle(invalid).validate() catch {
      Invalid(_) => ()
      error => raise error
    } noraise {
      _ => fail("invalid motion rule accepted")
    }
  }
}

///|
test "motion decoding rejects misspelled zones, null zones and fractional milliseconds" {
  for
    text in [
      (
        #|{"min_displacement":0.03,"hold_ms":2000,"zone_xyxy":[]}
      ),
      (
        #|{"min_displacement":0.03,"hold_ms":2000,"zones_xyxy":null}
      ),
      (
        #|{"min_displacement":0.03,"hold_ms":1.5}
      ),
    ] {
    let value = @json.parse(text)
    try @json.from_json(value) catch {
      @json.JsonDecodeError(_) => ()
    } noraise {
      (_ : MotionRule) => fail("expected malformed rule to fail decoding")
    }
  }
}

///|
test "motion accumulates displacement from the anchor and renews on media time" {
  let pixels = motion_fixture()
  let stationary = pixels.observe(None, 0.43, 0.5, 0L)
  assert_eq(
    pixels.observe(Some(stationary), 0.47, 0.5, 1L).active_until_us,
    200_001L,
  )
  let rule = { ..motion_fixture(), min_displacement: 0.125, }
  let first = rule.observe(None, 0.5, 0.5, 0L)
  let slow = rule.observe(Some(first), 0.5625, 0.5, 40_000L)
  assert_eq(slow.active_until_us, 0L)
  let moving = rule.observe(Some(slow), 0.625, 0.5, 90_000L)
  assert_eq(moving.active_until_us, 290_000L)
  let renewed = rule.observe(Some(moving), 0.625, 0.625, 210_000L)
  assert_eq(renewed.active_until_us, 410_000L)
  assert_eq(
    rule.observe(Some(renewed), 0.625, 0.62, 400_000L).active_until_us,
    410_000L,
  )
}

///|
test "zone filtering is local and preserves observation time for a stationary car" {
  let rule = motion_fixture(zones=Some([[0.2, 0.2, 0.5, 0.8]]))
  assert_true(rule.applies(0.2, 0.8))
  assert_false(rule.applies(0.51, 0.55))
  for x in [40.0, 65.0] {
    let runtime = Engine::new(motion_bundle(rule))
    for seq in [1, 2, 3] {
      ignore(runtime.apply(test_frame(seq, x + (seq % 2).to_double())))
    }
    let slices = runtime.apply(test_frame(4, x)).occupancy
    assert_eq(slices.length(), 2)
    for slice in slices {
      let parked = slice.region_id == 1 && x == 40.0
      assert_eq(slice.observed_us, 100_000L)
      assert_eq(slice.peak, if parked { 0 } else { 1 })
      assert_eq(slice.occupied_us, if parked { 0L } else { 100_000L })
      assert_eq(slice.vehicle_us, slice.occupied_us)
    }
  }
}

///|
test "motion expires exactly at the hold boundary and never survives track loss or a gap" {
  for mode in ["continuous", "missing", "gap"] {
    let hold_ms = if mode == "continuous" { 200 } else { 2000 }
    let runtime = Engine::new(motion_bundle({ ..motion_fixture(), hold_ms, }))
    for index, x in [35.0, 41.0, 47.0] {
      ignore(runtime.apply(test_frame(index + 1, x)))
    }
    let fourth = test_frame(4, 47.0)
    if mode != "gap" {
      let frame = if mode == "missing" {
        { ..fourth, detections: [], }
      } else {
        fourth
      }
      assert_eq(runtime.apply(frame).occupancy[0].peak, 1)
    }
    let fifth = runtime.apply(test_frame(5, 47.0))
    if mode == "gap" {
      assert_true(fifth.gap is Some(_))
      assert_eq(fifth.occupancy.length(), 0)
    } else {
      assert_eq(
        fifth.occupancy[0].peak,
        if mode == "continuous" {
          1
        } else {
          0
        },
      )
    }
    let sixth = runtime.apply(test_frame(6, 47.0))
    assert_eq(sixth.occupancy[0].peak, 0)
  }
}

///|
test "moving and parked tracks contribute independently to overlapping regions" {
  let runtime = Engine::new(motion_bundle(motion_fixture()))
  for index, x in [33.0, 38.0, 43.0, 48.0] {
    let frame = test_frame(index + 1, x)
    frame.detections.push(
      test_frame(index + 1, 70.0, bottom=78.0).detections[0],
    )
    let result = runtime.apply(frame)
    if index == 3 {
      assert_eq(result.occupancy[0].peak, 1)
      assert_eq(result.occupancy[0].vehicle_us, 100_000L)
      assert_eq(result.occupancy[1].peak, 2)
      assert_eq(result.occupancy[1].vehicle_us, 200_000L)
    }
  }
}
