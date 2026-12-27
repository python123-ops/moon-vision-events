///|
test "v8 requires two timely steps with a turn of at most 45 degrees" {
  let rule = { ..motion_fixture(), min_displacement: 0.125, }
  let first = rule.observe(None, 0.25, 0.5, 0L, confirm=true)
  let slow = rule.observe(Some(first), 0.3125, 0.5, 20_000L, confirm=true)
  let seed = rule.observe(Some(slow), 0.375, 0.5, 40_000L, confirm=true)
  assert_eq(seed.active_until_us, 0L)
  for (x, y) in [(0.25, 0.5), (0.375, 0.625), (0.5, 0.64)] {
    let turn = rule.observe(Some(seed), x, y, 70_000L, confirm=true)
    assert_eq(turn.active_until_us, 0L)
  }
  let expired = rule.observe(Some(seed), 0.5, 0.5, 240_000L, confirm=true)
  assert_eq(expired.active_until_us, 0L)
  let edge = rule.observe(Some(seed), 0.5, 0.625, 239_999L, confirm=true)
  assert_eq(edge.active_until_us, 439_999L)
  let turn = rule.observe(Some(edge), 0.375, 0.625, 260_000L, confirm=true)
  assert_eq(turn.active_until_us, 439_999L)
  let reverse = rule.observe(Some(turn), 0.25, 0.625, 280_000L, confirm=true)
  assert_eq(reverse.active_until_us, 480_000L)
}

///|
test "v8 ignores box oscillation while earlier motion schemas still accept one jump" {
  let bundle = motion_bundle(motion_fixture())
  for version in [4, 5, 6, 7, 8] {
    let runtime = Engine::new({ ..bundle, schema_version: version, })
    for i, x in [40.0, 46.0, 40.0, 46.0, 40.0] {
      let frame = runtime.apply(test_frame(i + 1, x))
      if i >= 3 {
        assert_eq(frame.occupancy[0].peak, if version == 8 { 0 } else { 1 })
        assert_eq(frame.occupancy[1].peak, 1)
        assert_eq(frame.occupancy[0].observed_us, 100_000L)
      }
    }
  }
}

///|
test "v8 waits for stable zone exit and reapplies motion filtering immediately on return" {
  let zone = motion_fixture(zones=Some([[0.2, 0.2, 0.5, 0.8]]))
  let bundle = motion_bundle(zone)
  for version in [7, 8] {
    let runtime = Engine::new({ ..bundle, schema_version: version, })
    for i, x in [49.0, 49.0, 51.0, 49.0, 51.0, 51.0, 49.0, 49.0] {
      let result = runtime.apply(test_frame(i + 1, x))
      if i >= 3 {
        let stable = i == 6
        let transient = (i == 3 || i == 5) && version == 7
        assert_eq(
          result.occupancy[0].peak,
          if stable || transient {
            1
          } else {
            0
          },
        )
        assert_eq(result.occupancy[1].peak, 1)
      }
    }
  }
}

///|
test "v8 pending motion never crosses missing observations or discontinuities" {
  let bundle = motion_bundle({ ..motion_fixture(), hold_ms: 2000, })
  for mode in ["continuous", "missing", "gap", "session"] {
    let runtime = Engine::new({ ..bundle, schema_version: 8, })
    for i, x in [35.0, 41.0, 41.0, 47.0, 47.0, 47.0] {
      if i == 2 && mode == "gap" {
        continue
      }
      let frame = test_frame(i + 1, x)
      let input = match mode {
        "missing" if i == 2 => { ..frame, detections: [], }
        "session" if i >= 2 => { ..frame, session_id: "new", }
        _ => frame
      }
      let result = runtime.apply(input)
      if i == 5 {
        assert_eq(
          result.occupancy[0].peak,
          if mode == "continuous" {
            1
          } else {
            0
          },
        )
        assert_eq(result.occupancy[1].peak, 1)
      }
    }
  }
}

///|
test "v8 has a distinct identity and inherits v7 lateral crossing evidence" {
  let config = { ..motion_bundle(motion_fixture()), schema_version: 8, }
  assert_eq(parse_bundle(config.to_json().stringify()).id(), config.id())
  assert_true(config.id() != { ..config, schema_version: 7, }.id())
  try Engine::new({ ..config, schema_version: 10, }) catch {
    Invalid(_) => ()
    error => raise error
  } noraise {
    _ => fail("unexpected future schema")
  }
  let path = [34.0, 40.0, 45.0, 53.0, 61.0, 69.0]
  let older = edge_run(edge_engine(version=7), 15.0, path)[0]
  let newer = edge_run(edge_engine(version=8), 15.0, path)[0]
  assert_eq(newer.direction, older.direction)
  assert_eq(newer.pts_us, older.pts_us)
  assert_eq(newer.confirmed_pts_us, older.confirmed_pts_us)
  assert_eq(newer.evidence_from_seq, older.evidence_from_seq)
  assert_eq(newer.evidence_to_seq, older.evidence_to_seq)
}
