///|
fn emerging_vehicle(
  version : Int32,
  first~ : Double = 0.16,
  second~ : Double = 0.19,
  third~ : Double = 0.65,
  turn~ : Bool = false,
  step~ : Int64 = 80_000L,
) -> Array[VisionEvent] raise {
  let camera = Engine::new({ ..test_bundle(), schema_version: version, })
  let events = []
  for i, x in [42.0, 46.0, if turn { 44.0 } else { 48.5 }, 49.5, 51.5, 56.0] {
    let score = [first, second, third, 0.6, 0.7, 0.7][i]
    let frame = { ..test_frame(i + 1, x, score~), pts_us: i.to_int64() * step, }
    events.push_iter(camera.apply(frame).events.iter())
  }
  events
}

///|
test "two weak seeds need rising scores and a strong consistent third observation" {
  assert_true(emerging_vehicle(13).is_empty())
  let events = emerging_vehicle(14)
  assert_eq(events.length(), 1)
  assert_eq(events[0].track_id, 1)
  assert_eq(events[0].evidence_from_seq, 4)
  assert_eq(events[0].evidence_to_seq, 6)
  assert_true(emerging_vehicle(14, first=0.14).is_empty())
  assert_true(emerging_vehicle(14, second=0.16).is_empty())
  assert_true(emerging_vehicle(14, third=0.39).is_empty())
  assert_true(emerging_vehicle(14, step=100_001L).is_empty())
  assert_false(emerging_vehicle(14, turn=true).iter().any(e => e.track_id == 1))
}

///|
fn near_line_stop(
  version : Int32,
  weak~ : Bool = false,
  jump~ : Bool = false,
  stalled~ : Bool = false,
  duplicate~ : Bool = false,
) -> Array[VisionEvent] raise {
  let camera = Engine::new({ ..test_bundle(), schema_version: version, })
  let path = Array::make(14, if duplicate { 22.0 } else { 45.0 })
  path.push(49.75)
  path.push_iter(Array::make(if stalled { 12 } else { 6 }, 50.25).iter())
  path.push_iter(
    [
      if jump {
        52.0
      } else {
        51.2
      },
      52.0,
      52.4,
      52.8,
      53.2,
      53.6,
      54.0,
      55.0,
      56.0,
    ].iter(),
  )
  let events = []
  for i, x in path {
    let score = if weak && i == 17 { 0.49 } else { 0.9 }
    let frame = test_frame(i + 1, x, score~)
    if duplicate {
      frame.detections.push(
        test_frame(i + 1, x, bottom=56.0, score=0.49).detections[0],
      )
    }
    events.push_iter(camera.apply(frame).events.iter())
  }
  events
}

///|
test "a slow departure keeps measured contact and confirmation alongside estimated time" {
  let old = near_line_stop(13)
  let next = near_line_stop(14)
  assert_eq(old.length(), 1)
  assert_eq(next.length(), 1)
  let e = next[0]
  assert_eq(e.raw_contact_us, Some(old[0].pts_us))
  assert_eq(old[0].pts_us, 1_450_000L)
  assert_true((e.pts_us - 1_731_250L).abs() <= 2L)
  assert_eq(e.evidence_from_seq, old[0].evidence_from_seq)
  assert_eq(e.confirmed_pts_us, old[0].confirmed_pts_us)
  assert_eq(e.evidence_to_seq, old[0].evidence_to_seq)
  assert_true(e.to_json() is { "raw_contact_us": "1450000", .. })
  assert_false(old[0].to_json() is { "raw_contact_us": _, .. })
  assert_true(near_line_stop(14, stalled=true).is_empty())
  assert_true(near_line_stop(14, weak=true).is_empty())
  assert_eq(near_line_stop(14, jump=true)[0].raw_contact_us, None)
  assert_eq(departure(14)[0].raw_contact_us, None)
}

///|
test "an estimated departure and a duplicate raw contact share the same measured crossing" {
  assert_eq(near_line_stop(13, duplicate=true).length(), 2)
  let hits = near_line_stop(14, duplicate=true)
  assert_eq(hits.length(), 1)
  assert_eq(hits[0].raw_contact_us, Some(1_450_000L))
}

///|
fn parallel_paths(
  version : Int32,
  offset : Double,
  different_class~ : Bool = false,
  two_lines~ : Bool = false,
) -> Array[VisionEvent] raise {
  let base = test_bundle()
  if two_lines {
    let lines = base.cameras[0].lines
    lines.push({ ..lines[0], id: 2, })
  }
  let camera = Engine::new({ ..base, schema_version: version, })
  let events = []
  for i, x in [33.0, 39.0, 45.0, 51.0, 57.0, 63.0] {
    let frame = test_frame(i + 1, x)
    let other = test_frame(i + 1, x, bottom=55.0 + offset).detections[0]
    frame.detections.push({
      ..other,
      class_id: if different_class {
        2
      } else {
        1
      },
    })
    events.push_iter(camera.apply(frame).events.iter())
  }
  events
}

///|
test "separate nearby vehicles and classes survive suppression of overlapping duplicate paths" {
  assert_eq(parallel_paths(13, 1.0).length(), 2)
  assert_eq(parallel_paths(14, 1.0).length(), 1)
  assert_eq(parallel_paths(14, 12.0).length(), 2)
  assert_eq(parallel_paths(14, 1.0, different_class=true).length(), 2)
  let pair = parallel_paths(14, 1.0, two_lines=true)
  assert_eq(pair.length(), 2)
  assert_true(pair[0].rule_id != pair[1].rule_id)
}

///|
fn edge_exit(
  version : Int32,
  mirror~ : Bool = false,
  stable~ : Int32 = 2,
  weak~ : Bool = false,
  on_edge~ : Bool = true,
  stationary_top~ : Bool = false,
  further~ : Bool = false,
  reverse~ : Bool = false,
) -> Array[VisionEvent] raise {
  let camera = edge_engine(version~, stable~)
  let events = []
  for
    i, bottom in [
      40.0,
      43.0,
      46.0,
      49.0,
      51.5,
      if further {
        54.0
      } else {
        51.5
      },
    ] {
    let frame = test_frame(
      i + 1,
      50.0,
      score=if weak && i == 4 { 0.4 } else { 0.8 },
    )
    let x = [15.0, 10.0, 6.0, 3.0, 0.0, 0.0][i] +
      (if on_edge { 0.0 } else { 3.0 })
    let x2 = [52.0, 48.0, 43.0, 40.0, 34.0, 28.0][i]
    let top = [10.0, 13.0, 16.0, 19.0, 22.0, 25.0][i]
    let box = frame.detections[0].xyxy
    box[0] = if mirror { 100.0 - x2 } else { x }
    box[2] = if mirror { 100.0 - x } else { x2 }
    box[1] = if stationary_top { 10.0 } else { top }
    box[3] = if reverse && i == 5 { 49.0 } else { bottom }
    events.push_iter(camera.apply(frame).events.iter())
  }
  events
}

///|
test "an exiting side crop needs two measured exits with a moving top and shrinking width" {
  assert_true(edge_exit(13).is_empty())
  assert_eq(edge_exit(14, further=true).length(), 1)
  for mirror in [true, false] {
    let hits = edge_exit(14, mirror~)
    assert_eq(hits.length(), 1)
    assert_eq(hits[0].evidence_from_seq, 4)
    assert_eq(hits[0].evidence_to_seq, 6)
    assert_eq(hits[0].raw_contact_us, None)
  }
  assert_true(edge_exit(14, stable=3).is_empty())
  assert_true(edge_exit(14, weak=true).is_empty())
  assert_true(edge_exit(14, reverse=true).is_empty())
  assert_true(edge_exit(14, on_edge=false).is_empty())
  assert_true(edge_exit(14, stationary_top=true).is_empty())
}

///|
fn end_pass(
  version : Int32,
  xs : Array[Double],
  weak~ : Bool = false,
  flipped~ : Bool = false,
) -> Array[VisionEvent] raise {
  let base = test_bundle()
  let lo = [0.25, 0.5]
  let hi = [0.75, 0.5]
  base.cameras[0].lines[0] = if flipped {
    { id: 1, start: hi, end: lo, }
  } else {
    { id: 1, start: lo, end: hi, }
  }
  let camera = Engine::new({ ..base, schema_version: version, })
  let events = []
  for i, bottom in [34.0, 42.0, 47.0, 49.0, 51.0, 58.0, 65.0] {
    let frame = test_frame(
      i + 1,
      xs[i],
      bottom~,
      score=if weak && i == 3 { 0.4 } else { 0.8 },
    )
    events.push_iter(camera.apply(frame).events.iter())
  }
  events
}

///|
test "dense endpoint uncertainty is symmetric and keeps perpendicular or well supported passes" {
  for
    xs in [
      [81.0, 79.0, 77.0, 75.5, 74.1, 72.0, 70.0],
      [76.0, 75.5, 74.9, 74.8, 74.6, 74.4, 74.2],
    ] {
    assert_eq(end_pass(13, xs).length(), 1)
    assert_true(end_pass(14, xs).is_empty())
    assert_true(end_pass(14, xs.map(x => 100.0 - x), flipped=true).is_empty())
  }
  let out = [63.0, 66.0, 69.0, 72.0, 74.0, 77.0, 80.0]
  assert_true(end_pass(14, out, weak=true).is_empty())
  assert_eq(end_pass(14, out).length(), 1)
  assert_eq(end_pass(14, Array::make(7, 75.0)).length(), 1)
  assert_eq(
    end_pass(14, [80.0, 79.0, 77.0, 76.0, 72.0, 70.0, 66.0]).length(),
    1,
  )
}

///|
fn opening_approach(
  version : Int32,
  late~ : Bool = false,
  growing~ : Bool = true,
) -> Array[VisionEvent] raise {
  let camera = edge_engine(version~)
  let events = []
  if late {
    ignore(camera.apply({ ..test_frame(1, 50.0), detections: [], }))
  }
  for i in 0..<=18 {
    let step = i.to_double()
    let frame = test_frame(i + (if late { 2 } else { 1 }), 50.0)
    let box = frame.detections[0].xyxy
    let half = if growing { 10.0 + step * 0.4 } else { 10.0 }
    box[0] = 50.0 - half
    box[2] = 50.0 + half
    box[1] = 14.0 + 0.18 * step
    box[3] = 44.0 + step
    events.push_iter(camera.apply(frame).events.iter())
  }
  events
}

///|
test "a cut-short first approach requires expansion and motion of both vertical bounds" {
  assert_true(opening_approach(13).is_empty())
  assert_eq(opening_approach(14).length(), 1)
  assert_true(opening_approach(14, late=true).is_empty())
  assert_true(opening_approach(14, growing=false).is_empty())
}
