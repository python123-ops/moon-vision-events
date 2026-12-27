///|
fn crowded_exit(
  version : Int32,
  interval~ : Int64 = 80_000L,
  other_class~ : Bool = false,
  reverse_order~ : Bool = false,
  reverse~ : Bool = false,
) -> Array[VisionEvent] raise {
  let runtime = Engine::new({ ..test_bundle(), schema_version: version, })
  let events = []
  for i, x in [25.0, 34.0, 42.0, 51.0, 55.0] {
    let frame = {
      ..test_frame(i + 1, if reverse { 100.0 - x } else { x }),
      pts_us: i.to_int64() * interval,
    }
    if i == 4 {
      let partial = test_frame(5, if reverse { 40.0 } else { 60.0 }, score=0.15)
      frame.detections.push({
        ..partial.detections[0],
        class_id: if other_class {
          2
        } else {
          1
        },
      })
      if reverse_order {
        frame.detections.rev_in_place()
      }
    }
    events.push_iter(runtime.apply(frame).events.iter())
  }
  events
}

///|
test "v10 resolves competing partial detections without changing the measured contact" {
  assert_true(crowded_exit(9).is_empty())
  for reverse in [false, true] {
    for reverse_order in [false, true] {
      let events = crowded_exit(10, reverse~, reverse_order~)
      assert_eq(events.length(), 1)
      let hit = events[0]
      assert_eq(hit.track_id, 1)
      assert_eq(hit.evidence_from_seq, 3)
      assert_eq(hit.evidence_to_seq, 5)
      assert_eq(hit.pts_us, 231_111L)
      assert_eq(hit.confirmed_pts_us, 320_000L)
      assert_eq(hit.xyxy[0], if reverse { 30.0 } else { 40.0 })
    }
  }
  assert_eq(crowded_exit(10, interval=100_000L).length(), 1)
  assert_true(crowded_exit(10, interval=100_001L).is_empty())
  assert_eq(crowded_exit(10, other_class=true).length(), 1)
}

///|
fn slow_exit(version : Int32, mode~ : String = "") -> Array[VisionEvent] raise {
  let runtime = Engine::new({ ..test_bundle(), schema_version: version, })
  let events = []
  for i, x in [42.0, 45.5, 49.0, 51.0, 54.0, 57.0] {
    let score = if i == 0 {
      if mode == "weak" {
        0.19
      } else {
        0.22
      }
    } else if mode == "weak_exit" && i == 3 {
      0.15
    } else {
      0.8
    }
    let frame = test_frame(
      i + 1,
      if mode == "turn" && i == 2 {
        44.5
      } else {
        x
      },
      score~,
    )
    let input = match (mode, i) {
      ("empty", 2) => { ..frame, detections: [], }
      ("class", 1) =>
        { ..frame, detections: [{ ..frame.detections[0], class_id: 2, }], }
      ("cut", _) if i >= 2 => { ..frame, seq: i + 2, }
      ("session", _) if i >= 2 => { ..frame, session_id: "next", seq: i - 1, }
      ("sparse", _) => { ..frame, pts_us: i.to_int64() * 110_000L, }
      _ => frame
    }
    events.push_iter(runtime.apply(input).events.iter())
  }
  events
}

///|
test "v10 checks weak starts with an aligned step and three strong exit samples" {
  assert_true(slow_exit(9).is_empty())
  let events = slow_exit(10)
  assert_eq(events.length(), 1)
  assert_eq(events[0].evidence_from_seq, 3)
  assert_eq(events[0].evidence_to_seq, 6)
  assert_true((events[0].pts_us - 250_000L).abs() <= 1L)
  for
    mode in [
      "empty", "class", "cut", "session", "turn", "weak", "weak_exit", "sparse",
    ] {
    assert_true(slow_exit(10, mode~).is_empty(), msg=mode)
  }
}

///|
fn partial_drift(
  version : Int32,
  clear~ : Bool = false,
) -> Array[VisionEvent] raise {
  let runtime = edge_engine(version~)
  let events = []
  for i, y in [40.0, 42.0, 45.0, 49.0, 55.0, 58.0, 60.0] {
    let frame = test_frame(
      i + 1,
      15.0 + i.to_double() * 7.0,
      bottom=y,
      score=0.35,
    )
    frame.detections[0].xyxy[1] = if clear && i == 6 { 18.0 } else { 15.0 }
    events.push_iter(runtime.apply(frame).events.iter())
  }
  events
}

///|
test "v10 waits for both vertical bounds when a partial box expands along a line" {
  let old = partial_drift(9)
  assert_eq(old.length(), 1)
  assert_true(partial_drift(10).is_empty())
  let verified = partial_drift(10, clear=true)
  assert_eq(verified.length(), 1)
  assert_eq(verified[0].pts_us, old[0].pts_us)
  assert_eq(verified[0].evidence_from_seq, 4)
  assert_eq(verified[0].evidence_to_seq, 7)
}
