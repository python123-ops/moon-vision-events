///|
fn edge_engine(
  version~ : Int32 = 7,
  stable~ : Int32 = 2,
  x_start~ : Double = 0.1,
  y_end~ : Double = 0.5,
) -> Engine raise {
  let bundle = test_bundle()
  bundle.cameras[0].lines[0] = {
    id: 1,
    start: [x_start, 0.5],
    end: [0.9, y_end],
  }
  Engine::new({ ..bundle, schema_version: version, stable_frames: stable, })
}

///|
fn edge_run(
  runtime : Engine,
  x : Double,
  bottoms : Array[Double],
) -> Array[VisionEvent] raise {
  let hits = []
  for i, bottom in bottoms {
    hits.push_iter(runtime.apply(test_frame(i + 1, x, bottom~)).events.iter())
  }
  hits
}

///|
test "v7 verifies both lateral edges and both directions using measured contact" {
  let forward = [34.0, 40.0, 45.0, 53.0, 61.0, 69.0]
  let reverse = [72.0, 64.0, 56.0, 48.0, 40.0, 34.0]
  for x in [15.0, 85.0] {
    assert_eq(edge_run(edge_engine(version=6), x, forward).length(), 0)
    let events = edge_run(edge_engine(), x, forward)
    assert_eq(events.length(), 1)
    let hit = events[0]
    assert_eq(hit.direction, "right_to_left")
    assert_eq(hit.evidence_from_seq, 3)
    assert_eq(hit.evidence_to_seq, 5)
    assert_true((hit.pts_us - 262_500L).abs() <= 1L)
    assert_eq(hit.confirmed_pts_us, 400_000L)
    assert_eq(hit.xyxy[3], 61.0)
    let back = edge_run(edge_engine(), x, reverse)
    assert_eq(back.length(), 1)
    assert_eq(back[0].direction, "left_to_right")
    assert_eq(edge_run(edge_engine(stable=3), x, forward)[0].evidence_to_seq, 6)
  }
}

///|
test "v7 lateral exceptions do not admit extension hits, oblique lines or ambiguous contacts" {
  let path = [34.0, 40.0, 45.0, 53.0, 61.0, 69.0]
  assert_eq(edge_run(edge_engine(x_start=0.2), 15.0, path).length(), 0)
  assert_eq(edge_run(edge_engine(y_end=0.6), 15.0, path).length(), 0)
  assert_eq(
    edge_run(edge_engine(), 15.0, [34.0, 40.0, 50.0, 61.0, 69.0]).length(),
    0,
  )
  // A first exit is insufficient even with two large, aligned steps.
  assert_eq(edge_run(edge_engine(), 15.0, [32.0, 45.0, 61.0]).length(), 0)
}

///|
test "v7 rejects an expanding crop, missing frames, weak contacts and hidden vertical bounds" {
  for
    mode in [
      "expansion", "missing", "weak_before", "weak_after", "corner", "both_edges",
      "gap",
    ] {
    let runtime = edge_engine()
    for i, bottom in [32.0, 38.0, 45.0, 54.0, 63.0, 72.0] {
      let weak = (mode == "weak_before" && i == 2) ||
        (mode == "weak_after" && i == 3)
      let frame = test_frame(
        i + 1,
        15.0,
        bottom~,
        score=if weak { 0.15 } else { 0.9 },
      )
      let box = frame.detections[0].xyxy
      if mode == "expansion" && i >= 2 {
        box[1] = 15.0
      }
      if mode == "corner" {
        box[1] = 0.0
      }
      if mode == "both_edges" {
        box[2] = 100.0
      }
      if mode == "gap" && i == 3 {
        ignore(
          runtime.interrupt({
            schema_version: 1,
            camera_id: "gate",
            session_id: "clip",
            reason: "stream_lost",
          }),
        )
      }
      let input = if mode == "missing" && i == 3 {
        { ..frame, detections: [], }
      } else {
        frame
      }
      assert_eq(runtime.apply(input).events.length(), 0)
    }
  }
}

///|
test "v7 requires the top to follow the bottom and preserves the original intersection time" {
  let runtime = edge_engine()
  for i, bottom in [32.0, 38.0, 45.0, 54.0, 63.0] {
    let frame = test_frame(i + 1, 15.0, bottom~)
    if i >= 2 {
      frame.detections[0].xyxy[1] = 15.0
    }
    assert_eq(runtime.apply(frame).events.length(), 0)
  }
  let last = test_frame(6, 15.0, bottom=68.0)
  last.detections[0].xyxy[1] = 25.0
  let events = runtime.apply(last).events
  assert_eq(events.length(), 1)
  assert_eq(events[0].evidence_from_seq, 3)
  assert_eq(events[0].evidence_to_seq, 6)
  assert_true((events[0].pts_us - 255_555L).abs() <= 1L)
}

///|
test "v7 a cancelled lateral crossing cannot lend its approach to later jitter" {
  let runtime = edge_engine()
  for i, bottom in [32.0, 40.0, 45.0, 55.0, 45.0, 48.0, 53.0, 57.0] {
    let x = if i < 4 { 15.0 } else { 17.0 }
    assert_eq(runtime.apply(test_frame(i + 1, x, bottom~)).events.length(), 0)
  }
}

///|
test "v7 confirms a short reversal using only the new segment after an outage" {
  let runtime = Engine::new({ ..test_bundle(), schema_version: 7, })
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
  let events = []
  for
    i, x in [
      48.0, 44.0, 40.0, 36.0, 36.0, 40.0, 44.0, 48.0, 52.0, 56.0, 60.0, 64.0,
    ] {
    events.push_iter(runtime.apply(test_frame(i + 4, x)).events.iter())
  }
  assert_eq(events.length(), 1)
  let event = events[0]
  assert_eq(event.segment_first_seq, 4)
  assert_eq(event.evidence_from_seq, 11)
  assert_eq(event.evidence_to_seq, 13)
  assert_eq(event.direction, "left_to_right")
  assert_true((event.pts_us - 1_050_000L).abs() <= 1L)
}

///|
test "v7 ignores late arrivals and stale turns after the initial observation window" {
  for mode in ["late", "stale"] {
    let runtime = Engine::new({ ..test_bundle(), schema_version: 7, })
    let route = [44.0, 40.0, 36.0, 36.0, 40.0, 44.0, 48.0, 52.0, 56.0]
    if mode == "late" {
      ignore(runtime.apply({ ..test_frame(1, 44.0), detections: [], }))
    }
    for i, x in route {
      let offset = if mode == "late" { 2 } else { 1 }
      let frame = test_frame(i + offset, x)
      let interval = if mode == "stale" { 400_000L } else { 100_000L }
      let result = runtime.apply({
        ..frame,
        pts_us: (frame.seq - 1).to_int64() * interval,
      })
      assert_eq(result.events.length(), 0)
      assert_true(result.gap is None)
    }
  }
}

///|
test "v7 does not use a single noisy extreme or evidence from before a discontinuity" {
  for mode in ["spike", "weak", "session", "empty", "skip", "jitter"] {
    let runtime = Engine::new({ ..test_bundle(), schema_version: 7, })
    let path = if mode == "jitter" {
      [44.0, 43.0, 44.0, 46.0, 48.0, 53.0, 56.0, 58.0]
    } else {
      [
        44.0,
        43.0,
        34.0,
        if mode == "spike" {
          43.0
        } else {
          35.0
        },
        44.0,
        48.0,
        53.0,
        58.0,
      ]
    }
    for i, x in path {
      let frame = test_frame(
        i + 1,
        x,
        score=if mode == "weak" && i == 3 { 0.15 } else { 0.9 },
      )
      let input = match mode {
        "empty" if i == 3 => { ..frame, detections: [], }
        "skip" if i >= 4 => { ..frame, seq: i + 2, }
        "session" if i >= 4 => { ..frame, session_id: "new", }
        _ => frame
      }
      assert_eq(runtime.apply(input).events.length(), 0)
    }
  }
}
