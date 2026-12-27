///|
fn departure(
  version : Int32,
  reverse~ : Bool = false,
  interval~ : Int64 = 80_000L,
  wait~ : Int32 = 14,
  mode~ : String = "",
) -> Array[VisionEvent] raise {
  let runtime = Engine::new({ ..test_bundle(), schema_version: version, })
  let events = []
  let path = Array::make(wait, 45.0)
  path.push_iter(
    [46.0, 47.0, 48.0, 49.0, 51.0, 52.0, 53.0, 54.0, 55.0, 56.0, 57.0].iter(),
  )
  for i, position in path {
    let x = if reverse { 100.0 - position } else { position }
    let score = if (mode == "weak" && i == 7) ||
      (mode == "late_weak" && i == wait + 6) {
      0.49
    } else {
      0.5
    }
    let bottom = if mode == "outside" { 84.0 } else { 55.0 }
    let frame = test_frame(i + 1, x, score~, bottom~)
    let frame = { ..frame, pts_us: i.to_int64() * interval, }
    let input = match (mode, i) {
      ("missing", 16) => { ..frame, detections: [], }
      ("gap", _) if i >= 16 => { ..frame, seq: i + 2, }
      ("session", _) if i >= 16 => { ..frame, session_id: "restart", }
      ("other_class", 16) =>
        { ..frame, detections: [{ ..frame.detections[0], class_id: 2, }], }
      ("stalled", _) if i >= wait + 5 =>
        { ..frame, detections: test_frame(i + 1, 55.0).detections, }
      ("timeout", _) if i > wait + 4 =>
        { ..frame, pts_us: frame.pts_us + 500_000L, }
      _ => frame
    }
    events.push_iter(runtime.apply(input).events.iter())
  }
  events
}

///|
test "v12 confirms a slow departure once and preserves the interpolated crossing" {
  assert_true(departure(11).is_empty())
  for reverse in [true, false] {
    let events = departure(12, reverse~)
    assert_eq(events.length(), 1)
    let hit = events[0]
    assert_eq(hit.pts_us, 1_400_000L)
    assert_eq(hit.confirmed_pts_us, 1_840_000L)
    assert_eq(hit.evidence_from_seq, 18)
    assert_eq(hit.evidence_to_seq, 24)
    assert_eq(
      hit.direction,
      if reverse {
        "right_to_left"
      } else {
        "left_to_right"
      },
    )
    assert_eq(hit.track_id, 1)
  }
  assert_eq(departure(12, interval=100_000L).length(), 1)
  assert_eq(departure(12, wait=10).length(), 1)
  assert_eq(departure(12, wait=125, mode="weak").length(), 1)
}

///|
test "v12 rejects weak, interrupted, short or sparse approaches and paths off the segment" {
  for
    mode in [
      "weak", "late_weak", "missing", "gap", "session", "other_class", "outside",
      "stalled", "timeout",
    ] {
    assert_true(departure(12, mode~).is_empty(), msg=mode)
  }
  assert_true(departure(12, interval=100_001L).is_empty())
  assert_true(departure(12, wait=8).is_empty())
  assert_true(departure(12, interval=40_000L, wait=30).is_empty())
}

///|
fn vertical_departure(mode : String) -> Array[VisionEvent] raise {
  let bundle = test_bundle()
  bundle.cameras[0].lines[0] = { id: 1, start: [0.1, 0.5], end: [0.9, 0.5], }
  let runtime = Engine::new({ ..bundle, schema_version: 12, })
  let events = []
  let path = Array::make(14, 45.0)
  let steps : Array[Double] = match mode {
    "step" => [55.0, 55.0, 55.0, 55.0, 55.1, 55.2]
    "spike" => [49.0, 51.0, 51.5, 52.0, 52.5, 53.0, 57.0]
    "reversal" => [49.0, 51.0, 52.0, 53.0, 52.0, 51.0, 49.0, 48.0, 47.0]
    _ => [49.0, 51.0, 52.0, 53.0, 54.0, 55.0, 56.0, 57.0, 58.0]
  }
  path.push_iter(steps.iter())
  for i, bottom in path {
    let frame = test_frame(i + 1, 50.0, bottom~)
    let box = frame.detections[0].xyxy
    if mode == "growing" {
      box[1] = 15.0 + (bottom - 45.0) / 4.0
    }
    if mode == "clipped" {
      box[0] = 0.0
    }
    events.push_iter(runtime.apply(frame).events.iter())
  }
  events
}

///|
test "v12 needs two clear exits, advancing vertical bounds and visible boxes" {
  assert_eq(vertical_departure("moving").length(), 1)
  for mode in ["step", "spike", "reversal", "growing", "clipped"] {
    assert_true(vertical_departure(mode).is_empty(), msg=mode)
  }
}

///|
test "v12 retains the v11 queue parser and assigns a new bundle identity" {
  let base = queue_bundle()
  let newer = { ..base, schema_version: 12, }
  let roundtrip = parse_bundle(newer.to_json().stringify())
  assert_true(roundtrip.id() != base.id())
  assert_eq(roundtrip.id(), newer.id())
  assert_eq(roundtrip.cameras[0].regions[0].queue.unwrap().hold_ms, 240)
  let input = newer.to_json()
  guard input is { "cameras": [{ "regions": [Object(fields), ..], .. }], .. } else {
    fail("invalid fixture")
  }
  fields["queue"] = Json::null()
  try parse_bundle(input.stringify()) catch {
    @json.JsonDecodeError(_) | Invalid(_) => ()
    error => raise error
  } noraise {
    _ => fail("a null queue must not disable filtering")
  }
}
