///|
fn opening_track(
  version : Int32,
  bottoms : Array[Double],
  mode~ : String = "",
  reverse~ : Bool = false,
  stable~ : Int32 = 2,
  step~ : Int64 = 100_000L,
) -> Array[VisionEvent] raise {
  let base = test_bundle()
  let line : LineRule = { id: 1, start: [0.2, 0.5], end: [0.8, 0.5], }
  base.cameras[0].lines[0] = if reverse {
    { ..line, start: line.end, end: line.start, }
  } else {
    line
  }
  base.cameras.push({ ..base.cameras[0], id: "other", })
  let engine = Engine::new({
    ..base,
    schema_version: version,
    stable_frames: stable,
  })
  let events = []
  let x = match mode {
    "edge" => 21.0
    "outside" => 18.0
    _ => 50.0
  }
  for i, bottom in bottoms {
    if mode == "disconnect" && i == 2 {
      ignore(
        engine.interrupt({
          schema_version: 1,
          camera_id: "gate",
          session_id: "clip",
          reason: "stream_lost",
        }),
      )
    }
    let score = if mode == "weak" && i == 2 { 0.49 } else { 0.9 }
    let frame = test_frame(i + 1, x, bottom~, score~)
    let box = frame.detections[0].xyxy
    if mode == "grow" {
      box[1] = 18.0
    }
    if mode == "crop" && i == 2 {
      box[1] = 1.0
    }
    let frame = { ..frame, pts_us: i.to_int64() * step, }
    let frame = match mode {
      "missing" if i == 2 => { ..frame, detections: [], }
      "gap" if i >= 2 => { ..frame, seq: i + 2, }
      "camera" if i >= 2 => { ..frame, camera_id: "other", }
      "session" if i >= 2 => { ..frame, session_id: "next", seq: i - 1, }
      "late" if i == 0 => { ..frame, detections: [], }
      _ => frame
    }
    events.push_iter(engine.apply(frame).events.iter())
  }
  events
}

///|
test "v16 confirms an observed opening crossing from sustained motion on both edges" {
  for reverse in [true, false] {
    for up in [true, false] {
      let rows = if up {
        [52.0, 48.0, 44.0, 40.0, 36.0, 32.0]
      } else {
        [48.0, 52.0, 56.0, 60.0, 64.0, 68.0]
      }
      assert_true(opening_track(15, rows, reverse~).is_empty())
      let events = opening_track(16, rows, reverse~)
      assert_eq(events.length(), 1)
      let hit = events[0]
      assert_eq(
        hit.direction,
        if up == reverse {
          "right_to_left"
        } else {
          "left_to_right"
        },
      )
      assert_eq(hit.evidence_from_seq, 1)
      assert_eq(hit.evidence_to_seq, 5)
      assert_true((hit.pts_us - 50_000L).abs() <= 1L)
      assert_eq(hit.confirmed_pts_us, 400_000L)
      assert_eq(hit.raw_contact_us, None)
    }
  }
}

///|
test "v16 opening evidence must be prompt, local and uninterrupted" {
  let rows = [48.0, 52.0, 56.0, 60.0, 64.0]
  for
    mode in [
      "edge", "outside", "grow", "weak", "gap", "missing", "crop", "disconnect",
      "camera", "session",
    ] {
    assert_true(opening_track(16, rows, mode~).is_empty(), msg=mode)
  }
  assert_true(opening_track(16, [48.0] + rows, mode="late").is_empty())
  assert_true(opening_track(16, rows, stable=5).is_empty())
  assert_true(opening_track(16, rows, step=100_001L).is_empty())
  let slow = [48.0, 52.0, 54.0, 56.0, 58.0, 60.0, 62.0, 64.0]
  assert_true(opening_track(16, slow).is_empty())
  assert_eq(opening_track(16, slow, step=80_000L).length(), 1)
}

///|
test "v16 rejects first-step touch, jitter, stops, reversals and single jumps" {
  for
    rows in [
      [50.0, 52.0, 56.0, 60.0, 64.0],
      [48.0, 50.0, 54.0, 60.0, 64.0],
      [49.9, 52.0, 56.0, 60.0, 64.0],
      [48.0, 50.1, 56.0, 60.0, 64.0],
      [48.0, 52.0, 52.0, 56.0, 64.0],
      [48.0, 52.0, 49.0, 56.0, 64.0],
      [48.0, 54.0, 56.0, 54.0, 64.0],
      [48.0, 64.0, 68.0, 72.0, 76.0],
      [48.0, 58.0, 68.0],
      [48.0, 62.0, 63.0, 64.0],
    ] {
    assert_true(opening_track(16, rows).is_empty())
  }
}
