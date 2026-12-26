///|
fn sparse_frames(
  positions : Array[Double],
  version~ : Int32 = 6,
  first_score~ : Double = 0.9,
  interval_us~ : Int64 = 200_000L,
  stable~ : Int32 = 2,
  threshold~ : Double = 0.1,
) -> Array[VisionEvent] raise {
  let runtime = Engine::new({
    ..test_bundle(),
    schema_version: version,
    stable_frames: stable,
    minimum_score: threshold,
  })
  let events = []
  for i, x in positions {
    let score = if i == 0 { first_score } else { 0.9 }
    let frame = {
      ..test_frame(i + 1, x, score~),
      pts_us: i.to_int64() * interval_us,
    }
    events.push_iter(runtime.apply(frame).events.iter())
  }
  events
}

///|
test "v6 verifies a long first link before reporting a measured crossing" {
  let route = [17.0, 54.0, 82.0]
  assert_eq(sparse_frames(route, version=5).length(), 0)
  assert_eq(sparse_frames(route, interval_us=80_000L).length(), 0)
  assert_eq(sparse_frames(route, interval_us=250_000L).length(), 1)
  assert_eq(sparse_frames(route, interval_us=250_001L).length(), 0)
  assert_eq(sparse_frames(route, interval_us=450_000L).length(), 0)
  let events = sparse_frames(route)
  assert_eq(events.length(), 1)
  assert_eq(events[0].evidence_from_seq, 1)
  assert_eq(events[0].evidence_to_seq, 3)
  assert_eq(events[0].confirmed_pts_us, 400_000L)
  assert_eq(events[0].pts_us, 178_378L)
  assert_eq(sparse_frames([83.0, 46.0, 18.0])[0].direction, "right_to_left")
}

///|
test "v6 never turns a distant parked box or reversal into a crossing" {
  for
    route in [
      [17.0, 54.0, 54.0, 54.0],
      [17.0, 54.0, 49.0, 42.0],
      [16.0, 70.0, 82.0],
    ] {
    assert_eq(sparse_frames(route).length(), 0)
  }
}

///|
test "v6 permits a weak seed only with sufficient displacement and two observed strong boxes" {
  let route = [30.0, 53.0, 74.0]
  assert_eq(sparse_frames(route, first_score=0.15).length(), 1)
  assert_eq(sparse_frames(route, first_score=0.15, version=5).length(), 0)
  assert_eq(sparse_frames(route, first_score=0.15, threshold=0.2).length(), 0)
  assert_eq(sparse_frames(route, first_score=0.15, stable=3).length(), 0)
  assert_eq(
    sparse_frames(route, first_score=0.15, interval_us=400_000L).length(),
    0,
  )
  assert_eq(sparse_frames([30.0, 53.0, 55.0], first_score=0.15).length(), 0)
  assert_eq(sparse_frames([44.0, 54.0, 70.0], first_score=0.15).length(), 0)
  assert_eq(
    sparse_frames(route, first_score=0.15, interval_us=80_000L).length(),
    0,
  )
}

///|
test "v6 weak seed loses contested detections to an established track" {
  let runtime = Engine::new({ ..test_bundle(), schema_version: 6, })
  let first = test_frame(1, 32.0, score=0.18)
  first.detections.push(test_frame(1, 26.0).detections[0])
  ignore(runtime.apply(first))
  ignore(runtime.apply({ ..test_frame(2, 55.0), pts_us: 200_000L, }))
  let events = runtime.apply({ ..test_frame(3, 80.0), pts_us: 400_000L, }).events
  assert_eq(events.length(), 1)
  assert_eq(events[0].track_id, 2)
}

///|
test "v6 cannot complete tentative motion after a gap or missing observation" {
  for mode in ["skip", "empty", "class", "session", "low"] {
    let runtime = Engine::new({ ..test_bundle(), schema_version: 6, })
    ignore(runtime.apply(test_frame(1, 17.0)))
    ignore(runtime.apply({ ..test_frame(2, 54.0), pts_us: 200_000L, }))
    let third = { ..test_frame(3, 82.0), pts_us: 400_000L, }
    let changed = match mode {
      "skip" => { ..third, seq: 4, }
      "empty" => { ..third, detections: [], }
      "class" =>
        { ..third, detections: [{ ..third.detections[0], class_id: 2, }], }
      "session" => { ..third, session_id: "another", }
      _ => { ..third, detections: [{ ..third.detections[0], score: 0.15, }], }
    }
    assert_eq(runtime.apply(changed).events.length(), 0)
  }
}

///|
test "v6 requires sufficient new evidence after a cut close to the line" {
  // After the first clear sample at 44, a short reversal ending at 60
  // has only 16 pixels of net progress on a 30-pixel box.
  let runtime = Engine::new({ ..test_bundle(), schema_version: 6, })
  for i, x in [60.0, 56.0, 52.0] {
    ignore(runtime.apply(test_frame(i + 1, x)))
  }
  ignore(
    runtime.interrupt({
      schema_version: 1,
      camera_id: "gate",
      session_id: "clip",
      reason: "stream_lost",
    }),
  )
  for i, x in [48.0, 44.0, 40.0, 36.0, 36.0, 40.0, 44.0, 48.0, 52.0, 56.0, 60.0] {
    assert_eq(runtime.apply(test_frame(i + 4, x)).events.length(), 0)
  }
  let events = runtime.apply(test_frame(15, 64.0)).events
  assert_eq(events.length(), 1)
  assert_eq(events[0].evidence_from_seq, 11)
  assert_eq(events[0].evidence_to_seq, 15)
}
