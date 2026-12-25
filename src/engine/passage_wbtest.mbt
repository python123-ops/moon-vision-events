///|
fn passage_engine(stable~ : Int32 = 2) -> Engine raise {
  Engine::new({ ..test_bundle(), schema_version: 5, stable_frames: stable, })
}

///|
test "v5 confirms a fast passage on three observations and preserves measured geometry" {
  let runtime = passage_engine()
  ignore(runtime.apply(test_frame(1, 22.0)))
  ignore(runtime.apply(test_frame(2, 40.0)))
  let result = runtime.apply(test_frame(3, 58.0))
  assert_eq(result.events.length(), 1)
  let event = result.events[0]
  assert_eq(event.track_id, 1)
  assert_eq(event.evidence_from_seq, 2)
  assert_eq(event.evidence_to_seq, 3)
  assert_eq(event.direction, "left_to_right")
  assert_eq(event.confirmed_pts_us, 200_000L)
  assert_true((event.pts_us - 155_555L).abs() <= 1L)
  assert_eq(event.xyxy[0], 43.0)
  assert_eq(runtime.apply(test_frame(4, 76.0)).events.length(), 0)
}

///|
test "v5 keeps stable frame overrides and observes both directions" {
  let runtime = passage_engine(stable=3)
  let events = []
  for i, x in [22.0, 40.0, 58.0, 68.0, 75.0, 75.0, 65.0, 52.0, 44.0, 35.0, 26.0] {
    events.push_iter(runtime.apply(test_frame(i + 1, x)).events.iter())
  }
  assert_eq(events.length(), 2)
  assert_eq(events[0].evidence_to_seq, 5)
  assert_eq(events[1].evidence_to_seq, 11)
  assert_eq(events[1].direction, "right_to_left")
  assert_eq(events[0].track_id, events[1].track_id)
  assert_true(events[0].event_id != events[1].event_id)
}

///|
test "v5 requires destination confirmation on a dense timeline" {
  let runtime = passage_engine()
  for i, x in [22.0, 40.0, 58.0] {
    let res = runtime.apply({
      ..test_frame(i + 1, x),
      pts_us: 40_000L * i.to_int64(),
    })
    assert_eq(res.events.length(), 0)
  }
  assert_eq(
    runtime.apply({ ..test_frame(4, 74.0), pts_us: 120_000L, }).events.length(),
    1,
  )
}

///|
test "v5 discards stale crossings when a vehicle stops on the destination side" {
  let runtime = passage_engine()
  for i, x in [44.0, 49.0, 52.0, 54.0] {
    assert_eq(runtime.apply(test_frame(i + 1, x)).events.length(), 0)
  }
  for seq in 5..<21 {
    assert_eq(runtime.apply(test_frame(seq, 54.0)).events.length(), 0)
  }
  assert_eq(runtime.apply(test_frame(21, 79.0)).events.length(), 0)
}

///|
test "v5 expires a prolonged stop exactly on the line before the first exit sample" {
  let runtime = passage_engine()
  for i, x in [22.0, 38.0] {
    ignore(runtime.apply(test_frame(i + 1, x)))
  }
  for seq in 3..<50 {
    assert_eq(runtime.apply(test_frame(seq, 50.0)).events.length(), 0)
  }
  for i, x in [61.0, 76.0, 82.0] {
    assert_eq(runtime.apply(test_frame(i + 50, x)).events.length(), 0)
  }
}

///|
test "v5 scales predicted motion with irregular media time and keeps the measured crossing" {
  let runtime = passage_engine()
  for index, value in [(0L, 18.0), (80_000L, 31.0)] {
    let (pts_us, x) = value
    ignore(runtime.apply({ ..test_frame(index + 1, x), pts_us, }))
  }
  let hits = runtime.apply({ ..test_frame(3, 57.0), pts_us: 240_000L, }).events
  assert_eq(hits.length(), 1)
  assert_true((hits[0].pts_us - 196_923L).abs() <= 1L)
  assert_eq(hits[0].confirmed_pts_us, 240_000L)
}

///|
test "v5 never projects through a missing observation or a camera discontinuity" {
  for mode in ["empty", "gap", "session", "class", "jump", "shape"] {
    let runtime = passage_engine()
    ignore(runtime.apply(test_frame(1, 22.0)))
    ignore(runtime.apply(test_frame(2, 40.0)))
    let frame = test_frame(3, 58.0)
    let third = match mode {
      "empty" => { ..frame, detections: [], }
      "session" => { ..frame, session_id: "next", }
      "gap" => test_frame(4, 58.0)
      "class" =>
        { ..frame, detections: [{ ..frame.detections[0], class_id: 2, }], }
      "shape" =>
        {
          ..frame,
          detections: [
            { ..frame.detections[0], xyxy: [53.0, 45.0, 63.0, 55.0], },
          ],
        }
      _ => { ..frame, pts_us: 950_000L, }
    }
    let res = runtime.apply(third)
    assert_eq(res.events.length(), 0)
    assert_eq(
      res.gap is Some(_),
      mode == "session" || mode == "gap" || mode == "jump",
    )
    let next = {
      ..test_frame(third.seq + 1, 74.0),
      session_id: third.session_id,
      pts_us: third.pts_us + 100_000L,
    }
    assert_eq(runtime.apply(next).events.length(), 0)
  }
}

///|
test "v5 ignores stationary jitter, clipped boxes and crossings beyond the line" {
  for mode in ["jitter", "clipped", "outside"] {
    let runtime = passage_engine()
    let xs = if mode == "jitter" {
      [44.0, 48.0, 54.0, 56.0, 47.0, 43.0]
    } else {
      [25.0, 37.0, 48.0, 56.0, 66.0, 75.0]
    }
    for i, x in xs {
      let frame = test_frame(
        i + 1,
        x,
        bottom=if mode == "outside" { 90.0 } else { 55.0 },
      )
      if mode == "clipped" {
        frame.detections[0].xyxy[1] = 0.0
      }
      assert_eq(runtime.apply(frame).events.length(), 0)
    }
  }
}

///|
test "v5 keeps a line contact time and only confirms with a strong observation" {
  let runtime = passage_engine()
  for i, x in [25.0, 35.0, 50.0, 58.0, 64.0] {
    let score = if i >= 3 { 0.18 } else { 0.90 }
    assert_eq(runtime.apply(test_frame(i + 1, x, score~)).events.length(), 0)
  }
  let result = runtime.apply(test_frame(6, 70.0))
  assert_eq(result.events.length(), 1)
  assert_eq(result.events[0].pts_us, 200_000L)
  assert_eq(result.events[0].confirmed_pts_us, 500_000L)
}

///|
test "v5 resolves simultaneous opposing trajectories one to one, independently of detector order" {
  let first = passage_engine()
  let repeat = passage_engine()
  let events = []
  for i, x in [20.0, 32.0, 44.0, 56.0, 68.0, 80.0] {
    let frame = test_frame(i + 1, x)
    frame.detections.push(test_frame(i + 1, 100.0 - x).detections[0])
    let res = first.apply(frame)
    let second = if i % 2 == 1 {
      repeat.apply({
        ..frame,
        detections: [frame.detections[1], frame.detections[0]],
      })
    } else {
      repeat.apply(frame)
    }
    assert_eq(
      ToJson::to_json(res.events).stringify(),
      ToJson::to_json(second.events).stringify(),
    )
    events.push_iter(res.events.iter())
  }
  assert_eq(events.length(), 2)
  assert_true(events[0].track_id != events[1].track_id)
  assert_true(events[0].direction != events[1].direction)
  for event in events {
    assert_true((event.pts_us - 250_000L).abs() <= 1L)
  }
}

///|
test "v5 keeps v4 motion occupancy on exactly the same observations" {
  let bundle = motion_bundle(motion_fixture())
  let baseline = Engine::new(bundle)
  let candidate = Engine::new({ ..bundle, schema_version: 5, })
  for i, x in [34.0, 34.0, 40.0, 45.0, 55.0, 62.0, 68.0, 68.0, 68.0, 68.0] {
    let frame = test_frame(i + 1, x)
    let expected = baseline.apply(frame).occupancy
    let actual = candidate.apply(frame).occupancy
    assert_eq(actual.length(), expected.length())
    for j, stats in actual {
      assert_eq(stats.observed_us, expected[j].observed_us)
      assert_eq(stats.occupied_us, expected[j].occupied_us)
      assert_eq(stats.vehicle_us, expected[j].vehicle_us)
      assert_eq(stats.peak, expected[j].peak)
    }
  }
}
