///|
fn queued_track(
  version : Int32,
  mode~ : String = "",
  reverse~ : Bool = false,
  up~ : Bool = false,
  stable~ : Int32 = 2,
  steps~ : Int32 = 8,
) -> Array[VisionEvent] raise {
  let base = test_bundle()
  let line : LineRule = { id: 1, start: [0.2, 0.5], end: [0.8, 0.5], }
  base.cameras[0].lines[0] = if reverse {
    { ..line, start: line.end, end: line.start, }
  } else {
    line
  }
  let engine = Engine::new({
    ..base,
    schema_version: version,
    stable_frames: stable,
  })
  let events = []
  // The first sample beyond the line is at index 30. All positions before
  // index 24 are stationary. Only the last four exit samples are strong.
  for i in 0..<=(30 + steps) {
    let d = i - 30
    let y = match mode {
      "jitter" if d > 0 => if d % 2 == 0 { 50.6 } else { 50.4 }
      "stop" if d > 0 => 50.5
      "jump" if d > 0 => 57.0 + d.to_double() * 0.05
      "reverse" if d == 4 => 52.0
      _ => 50.5 + d.max(-6).to_double()
    }
    let bottom = if up { 100.0 - y } else { y }
    let score = match mode {
      "weak" if d == 1 => 0.24
      "late" if d == 5 => 0.49
      _ => if d < 5 { 0.4 } else { 0.9 }
    }
    let x = if mode == "outside" { 18.0 } else { 50.0 }
    let frame = test_frame(i + 1, x, bottom~, score~)
    let box = frame.detections[0].xyxy
    if mode == "grow" && d >= 0 {
      box[1] = 20.5
    }
    if mode == "crop" && d == 2 {
      box[1] = 1.0
    }
    if mode == "interrupt" && d == 2 {
      ignore(
        engine.interrupt({
          schema_version: 1,
          camera_id: "gate",
          session_id: "clip",
          reason: "stream_lost",
        }),
      )
    }
    let pts_us = i.to_int64() * 80_000L +
      (match mode {
        "short" => -i.min(20).to_int64() * 30_000L
        "sparse" if d >= 2 => 20_001L
        "fast" if d >= 0 => -d.to_int64() * 10_000L
        "seven" if d >= 0 => d.to_int64() * 20_000L
        _ => 0L
      })
    let frame = { ..frame, pts_us, }
    let frame = match mode {
      "missing" if d == 2 => { ..frame, detections: [], }
      "gap" if d >= 2 => { ..frame, seq: i + 2, }
      "session" if d >= 2 => { ..frame, session_id: "next", }
      _ => frame
    }
    events.push_iter(engine.apply(frame).events.iter())
  }
  events
}

///|
test "v17 recovers a measured queue departure once in either direction" {
  for reverse in [true, false] {
    for up in [true, false] {
      assert_true(queued_track(16, reverse~, up~).is_empty())
      let events = queued_track(17, reverse~, up~, steps=11)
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
      assert_eq(hit.evidence_from_seq, 30)
      assert_eq(hit.evidence_to_seq, 39)
      assert_true((hit.pts_us - 2_360_000L).abs() <= 1L)
      assert_eq(hit.confirmed_pts_us, 3_040_000L)
      assert_eq(hit.raw_contact_us, None)
    }
  }
}

///|
test "v17 keeps the exit continuous and respects the configured stability" {
  for
    mode in [
      "short", "sparse", "fast", "weak", "late", "crop", "outside", "missing", "gap",
      "interrupt", "session",
    ] {
    assert_true(queued_track(17, mode~).is_empty(), msg=mode)
  }
  assert_eq(queued_track(17, stable=8).length(), 1)
  assert_true(queued_track(17, mode="seven", steps=7).is_empty())
}

///|
test "v17 excludes stationary boxes, jumps, reversals and one-edge growth" {
  for mode in ["stop", "jitter", "jump", "reverse", "grow"] {
    assert_true(queued_track(17, mode~).is_empty(), msg=mode)
  }
}
