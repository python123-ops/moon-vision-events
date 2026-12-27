///|
fn interval_engine(version~ : Int32 = 9, stable~ : Int32 = 2) -> Engine raise {
  let rule = motion_fixture(zones=Some([[0.4, 0.2, 0.6, 0.8]]))
  Engine::new({
    ..motion_bundle(rule),
    schema_version: version,
    stable_frames: stable,
  })
}

///|
test "v9 retains an existing motion zone until the anchor clears the margin" {
  let rule = {
    ..motion_fixture(zones=Some([[0.25, 0.25, 0.5, 0.75]])),
    min_displacement: 0.125,
  }
  let fresh = rule.observe(None, 0.54, 0.5, 0L, hysteresis=true)
  assert_eq(fresh.outside_frames, 1)
  let edge = rule.observe(Some(fresh), 0.5, 0.5, 10L, hysteresis=true)
  let jitter = rule.observe(Some(edge), 0.625, 0.5, 20L, hysteresis=true)
  assert_eq(jitter.outside_frames, 0)
  assert_eq(rule.observe(Some(edge), 0.625, 0.5, 20L).outside_frames, 1)
  let cleared = rule.observe(Some(jitter), 0.626, 0.5, 30L, hysteresis=true)
  assert_eq(cleared.outside_frames, 1)
  assert_eq(
    rule.observe(Some(cleared), 0.54, 0.5, 40L, hysteresis=true).outside_frames,
    2,
  )
  assert_eq(
    rule.observe(Some(cleared), 0.5, 0.5, 40L, hysteresis=true).outside_frames,
    0,
  )
}

///|
test "v9 corrects just the interval awaiting confirmation, including both sides of a window" {
  for version in [8, 9] {
    let runtime = interval_engine(version~)
    for i, x in [16.0, 17.0, 22.0, 26.0, 22.0, 18.0, 16.0] {
      let input = {
        ..test_frame(i + 1, x),
        pts_us: 750_000L + 100_000L * i.to_int64(),
      }
      let result = runtime.apply(input)
      if i == 3 {
        assert_eq(result.occupancy.length(), 4)
        for part in result.occupancy {
          let corrected = part.region_id == 1 && version == 9
          assert_eq(part.observed_us, 50_000L)
          assert_eq(part.occupied_us, if corrected { 50_000L } else { 0L })
          assert_eq(part.vehicle_us, part.occupied_us)
        }
      }
      if i == 6 {
        assert_eq(result.occupancy[0].peak, if version == 9 { 0 } else { 1 })
        assert_eq(result.occupancy[1].peak, 1)
      }
    }
  }
}

///|
test "v9 does not backdate a single observation or revise an already emitted interval" {
  let instant = interval_engine(stable=1)
  ignore(instant.apply(test_frame(1, 16.0)))
  let entered = instant.apply(test_frame(2, 22.0))
  assert_eq(entered.occupancy[0].occupied_us, 0L)
  assert_eq(instant.apply(test_frame(3, 25.0)).occupancy[0].peak, 1)
  let slow = interval_engine(stable=3)
  ignore(slow.apply(test_frame(1, 31.0)))
  let unconfirmed = slow.apply(test_frame(2, 31.0))
  let confirmed = slow.apply(test_frame(3, 31.0))
  assert_eq(unconfirmed.occupancy[0].peak, 0)
  assert_eq(confirmed.occupancy[0].peak, 1)
}

///|
test "v9 never carries a pending entry through loss, discontinuity or a different session" {
  for mode in ["loss", "gap", "session"] {
    let runtime = interval_engine()
    ignore(runtime.apply(test_frame(1, 30.0)))
    if mode == "loss" {
      let empty = runtime.apply({ ..test_frame(2, 30.0), detections: [], })
      assert_eq(empty.occupancy[0].peak, 0)
    }
    let input = test_frame(3, 30.0)
    let returned = runtime.apply(
      if mode == "session" {
        { ..input, session_id: "b", seq: 1, }
      } else {
        input
      },
    )
    if mode == "loss" {
      assert_eq(returned.occupancy[0].peak, 0)
    } else {
      assert_true(returned.occupancy.is_empty())
      assert_true(returned.gap is Some(_))
    }
  }
}

///|
test "v9 counts independent vehicles and keeps ordinary regions on their original clock" {
  let runtime = interval_engine()
  let a = test_frame(1, 30.0)
  let b = test_frame(1, 70.0)
  let both = { ..a, detections: [a.detections[0], b.detections[0]], }
  ignore(runtime.apply(both))
  let next = runtime.apply({ ..both, seq: 2, pts_us: 100_000L, })
  assert_eq(next.occupancy[0].peak, 2)
  assert_eq(next.occupancy[0].vehicle_us, 200_000L)
  assert_eq(next.occupancy[0].occupied_us, 100_000L)
  assert_eq(next.occupancy[1].peak, 0)
  assert_true(runtime.bundle_id != interval_engine(version=8).bundle_id)
}
