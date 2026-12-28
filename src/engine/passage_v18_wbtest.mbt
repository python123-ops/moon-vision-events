///|
test "v18 confirms a steady departure early with the original measured time" {
  for reverse in [true, false] {
    for up in [true, false] {
      let original = queued_track(17, mode="late", steps=11, reverse~, up~)
      let early = queued_track(18, mode="late", steps=11, reverse~, up~)
      assert_eq(original.length(), 1)
      assert_eq(early.length(), 1)
      let hit = early[0]
      assert_eq(hit.pts_us, original[0].pts_us)
      assert_eq(hit.raw_contact_us, original[0].raw_contact_us)
      assert_eq(hit.direction, original[0].direction)
      assert_eq(hit.evidence_from_seq, original[0].evidence_from_seq)
      assert_eq(hit.evidence_to_seq, 39)
      assert_eq(hit.confirmed_pts_us, 3_040_000L)
      assert_eq(original[0].confirmed_pts_us - hit.confirmed_pts_us, 80_000L)
    }
  }
}

///|
test "v18 retains the stability, continuity and elapsed time requirements" {
  for
    mode in [
      "short", "sparse", "fast", "weak", "crop", "outside", "missing", "gap", "interrupt",
      "session", "stop", "jitter", "jump", "reverse", "grow",
    ] {
    assert_true(queued_track(18, mode~).is_empty(), msg=mode)
  }
  assert_true(queued_track(18, mode="seven", steps=7).is_empty())
}

///|
/// All trajectories end with enough net displacement for a crossing.
/// Only the steady one supports confirmation despite a moderate score.
fn exit_window(
  dip : Int32,
  mode~ : String = "",
  steps~ : Int32 = 8,
) -> Array[VisionEvent] raise {
  let base = test_bundle()
  base.cameras[0].lines[0] = { id: 1, start: [0.2, 0.5], end: [0.8, 0.5], }
  let engine = Engine::new({ ..base, schema_version: 18, })
  let events = []
  for i in 0..<=(30 + steps) {
    let d = i - 30
    let score = match mode {
      "low" if d == 2 => 0.399
      "two" if d == 5 => 0.45
      _ if d < 0 || d == dip => 0.4
      _ => 0.5
    }
    let bottom = match mode {
      "leap" if d > 0 => 54.5 + d.to_double() * 0.25
      _ => 50.5 + d.max(-6).to_double() * 0.75
    }
    let frame = test_frame(i + 1, 50.0, bottom~, score~)
    if mode == "single" && d > 0 {
      frame.detections[0].xyxy[1] = 20.5
    }
    let frame = { ..frame, pts_us: i.to_int64() * 80_000L, }
    events.push_iter(engine.apply(frame).events.iter())
  }
  events
}

///|
test "v18 bounds confidence dips and caps the contribution from a single step" {
  for dip in [5, 6, 7] {
    assert_eq(exit_window(dip).length(), 1)
  }
  assert_true(exit_window(8).is_empty())
  for mode in ["low", "two", "leap", "single"] {
    assert_true(exit_window(7, mode~).is_empty(), msg=mode)
  }
  // A single low score rules out the shortcut but keeps the normal path.
  let late = exit_window(7, mode="low", steps=12)
  assert_eq(late.length(), 1)
  assert_eq(late[0].evidence_to_seq, 42)
}
