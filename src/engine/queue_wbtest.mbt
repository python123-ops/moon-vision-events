///|
fn queue_bundle(
  hold~ : Int32 = 240,
  masks~ : Array[Array[Double]] = [],
  stable~ : Int32 = 2,
) -> Bundle {
  let bundle = test_bundle()
  let camera = bundle.cameras[0]
  let region = camera.regions[0]
  let queue = Some(QueueRule::{ hold_ms: hold, exclude_centers_xyxy: masks, })
  let regions = [{ ..region, queue, }, { ..region, id: 2, }]
  {
    ..bundle,
    schema_version: 11,
    stable_frames: stable,
    cameras: [{ ..camera, regions, }],
  }
}

///|
fn queue_empty(seq : Int32) -> DetectionFrame {
  { ..test_frame(seq, 40.0), detections: [], }
}

///|
test "queue settings require schema 11, valid rectangles and no motion filter" {
  let cfg = queue_bundle()
  let restored = parse_bundle(cfg.to_json().stringify())
  assert_eq(restored.id(), cfg.id())
  assert_true(cfg.id() != queue_bundle(hold=0).id())
  assert_true(cfg.id() != queue_bundle(masks=[[0, 0, 0.1, 0.2]]).id())
  let camera = cfg.cameras[0]
  let conflict = { ..camera.regions[0], motion: Some(motion_fixture()), }
  for
    bad in [
      { ..cfg, schema_version: 10, },
      { ..cfg, cameras: [{ ..camera, regions: [conflict], }], },
      queue_bundle(hold=501),
      queue_bundle(hold=-1),
      queue_bundle(masks=[[0.3, 0.5, 0.3, 0.8]]),
      queue_bundle(masks=[[0, 0, 1, 1.01]]),
      queue_bundle(masks=[[0, 0, 1]]),
      queue_bundle(masks=Array::make(17, [0, 0, 1, 1])),
    ] {
    try Engine::new(bad) catch {
      _ => ()
    } noraise {
      _ => fail("invalid queue rule was accepted")
    }
  }
}

///|
test "queue payload rejects unknown keys and fractional or absent hold values" {
  let cases : Array[Json] = [
    { "hold_ms": 1.5, "exclude_centers_xyxy": [] },
    { "hold_ms": 500, "exclude_center_xyxy": [] },
    { "hold_ms": 100, "exclude_centers_xyxy": [], "extra": 1 },
    { "exclude_centers_xyxy": [] },
    { "hold_ms": 0, "exclude_centers_xyxy": @json.null },
  ]
  for value in cases {
    try @json.from_json(value) catch {
      @json.JsonDecodeError(_) => ()
    } noraise {
      (_ : QueueRule) => fail("malformed queue payload")
    }
  }
}

///|
test "a null or misspelled queue cannot silently bypass exclusions" {
  for key in ["queue", "queues", "exclude_centers_xyxy"] {
    let value = queue_bundle().to_json()
    guard value is { "cameras": [{ "regions": [Object(fields), ..], .. }], .. } else {
      fail("invalid fixture")
    }
    fields[key] = @json.null
    try parse_bundle(value.stringify()) catch {
      _ => ()
    } noraise {
      _ => fail("invalid queue policy accepted")
    }
  }
}

///|
test "a brief pair cannot create a long hold and a strong seed may use a weak match" {
  for count in [2, 5] {
    let runtime = Engine::new(queue_bundle(hold=480))
    for i in 1..<=count {
      let score = if i == 1 { 0.9 } else { 0.2 }
      ignore(runtime.apply(test_frame(i, 40.0, score~)))
    }
    ignore(runtime.apply(queue_empty(count + 1)))
    let missed = runtime.apply(queue_empty(count + 2))
    assert_eq(missed.occupancy[0].peak, if count == 2 { 0 } else { 1 })
    assert_eq(missed.occupancy[1].peak, 0)
  }
}

///|
test "mask-only queues never coast after a lost detection" {
  let runtime = Engine::new(queue_bundle(hold=0))
  for i in 1..<=4 {
    ignore(runtime.apply(test_frame(i, 40.0)))
  }
  assert_eq(runtime.apply(queue_empty(5)).occupancy[0].peak, 1)
  assert_eq(runtime.apply(queue_empty(6)).occupancy[0].peak, 0)
}

///|
test "queue masks use half-open centres independently of bottom-centre occupancy" {
  let config = queue_bundle(masks=[[0.4, 0.4, 0.6, 0.5]])
  for
    sample in [
      (40.0, 55.0, 0),
      (60.0, 55.0, 1),
      (50.0, 65.0, 1),
      (50.0, 60.0, 0),
    ] {
    let (x, y, expected) = sample
    let engine = Engine::new(config)
    for i in 1..<=5 {
      let r = engine.apply(test_frame(i, x, bottom=y))
      if i == 5 {
        assert_eq(r.occupancy[0].peak, expected)
        assert_eq(r.occupancy[1].peak, 1)
      }
    }
  }
}

///|
test "an observed outage may extend only one vehicle, never invent another" {
  let engine = Engine::new(queue_bundle(hold=200))
  for i in 1..<=6 {
    let a = test_frame(i, 33.0)
    let b = test_frame(i, 67.0)
    let r = engine.apply({
      ..a,
      detections: [a.detections[0], b.detections[0]],
    })
    if i == 6 {
      assert_eq(r.occupancy[0].peak, 2)
      assert_eq(r.occupancy[0].vehicle_us, 200_000L)
    }
  }
  let observed = engine.apply(queue_empty(7))
  assert_eq(observed.occupancy[0].peak, 2)
  let held = engine.apply(queue_empty(8))
  assert_eq(held.occupancy[0].peak, 1)
  assert_eq(held.occupancy[0].vehicle_us, 100_000L)
  assert_eq(held.occupancy[1].peak, 0)
  assert_eq(engine.apply(queue_empty(9)).occupancy[0].peak, 0)
}

///|
test "a hold cannot cross a session change, missing sequence, reset or explicit gap" {
  for mode in ["gap", "session", "missing", "reset", "resolution", "time"] {
    let engine = Engine::new(queue_bundle(hold=500))
    for i in 1..<=4 {
      ignore(engine.apply(test_frame(i, 40.0)))
    }
    let next = queue_empty(5)
    let first = match mode {
      "gap" => {
        ignore(
          engine.interrupt({
            schema_version: 1,
            camera_id: "gate",
            session_id: "clip",
            reason: "stop",
          }),
        )
        next
      }
      "session" => { ..next, session_id: "later", }
      "missing" => { ..next, seq: 6, }
      "resolution" => { ..next, width: 200, }
      "time" => { ..next, pts_us: 100_000L, }
      _ => {
        engine.reset_camera("gate")
        next
      }
    }
    assert_true(engine.apply(first).occupancy.is_empty())
    let second = {
      ..first,
      seq: first.seq + 1,
      pts_us: first.pts_us + 100_000L,
    }
    assert_eq(engine.apply(second).occupancy[0].peak, 0)
  }
}

///|
test "queue hold counts complete intervals only, even when a window cuts through" {
  for limit in [199, 200] {
    let engine = Engine::new(queue_bundle(hold=limit))
    for i in 1..<=5 {
      ignore(
        engine.apply({
          ..test_frame(i, 40.0),
          pts_us: 450_000L + (i - 1).to_int64() * 100_000L,
        }),
      )
    }
    ignore(engine.apply({ ..queue_empty(6), pts_us: 950_000L, }))
    let crossing = engine.apply({ ..queue_empty(7), pts_us: 1_050_000L, })
    assert_eq(crossing.occupancy.length(), 4)
    for slice in crossing.occupancy {
      assert_eq(slice.observed_us, 50_000L)
      let expected = if limit == 200 && slice.region_id == 1 {
        50_000L
      } else {
        0L
      }
      assert_eq(slice.occupied_us, expected)
    }
  }
}

///|
test "weak detections, duplicates, isolated observations and class changes cannot seed holds" {
  for mode in ["weak", "duplicate", "class", "motion", "insufficient"] {
    let engine = Engine::new(
      queue_bundle(hold=500, stable=if mode == "insufficient" { 3 } else { 2 }),
    )
    let first = test_frame(
      1,
      40.0,
      score=if mode == "weak" { 0.2 } else { 0.9 },
    )
    let d = first.detections[0]
    let second = match mode {
      "duplicate" => queue_empty(2)
      "motion" => test_frame(2, 60.0)
      "class" =>
        {
          ..first,
          seq: 2,
          pts_us: 100_000L,
          detections: [{ ..d, class_id: 2, }],
        }
      _ => { ..first, seq: 2, pts_us: 100_000L, }
    }
    ignore(
      engine.apply(
        if mode == "duplicate" {
          { ..first, detections: [d, d], }
        } else {
          first
        },
      ),
    )
    ignore(engine.apply(second))
    ignore(engine.apply(queue_empty(3)))
    assert_eq(engine.apply(queue_empty(4)).occupancy[0].peak, 0)
  }
}

///|
test "queue support is revoked when the vehicle visibly enters an exclusion" {
  let engine = Engine::new(queue_bundle(hold=500, masks=[[0.5, 0.1, 0.8, 0.6]]))
  for i in 1..<=4 {
    ignore(engine.apply(test_frame(i, 49.0)))
  }
  ignore(engine.apply(test_frame(5, 51.0)))
  let masked = engine.apply(queue_empty(6))
  assert_eq(masked.occupancy[0].peak, 0)
  assert_eq(masked.occupancy[1].peak, 1)
}

///|
test "queue polygons support concave regions and exclude vertices and edges" {
  let area = queue_bundle().cameras[0].regions[0]
  let rule = {
    ..area,
    vertices: [[0, 0], [1, 0], [1, 0.5], [0.5, 0.5], [0.5, 1], [0, 1]],
  }
  assert_true(rule.queue_interior(0.25, 0.75))
  assert_true(rule.queue_interior(0.75, 0.25))
  assert_false(rule.queue_interior(0.75, 0.75))
  assert_false(rule.queue_interior(0.5, 0.5))
  assert_false(rule.queue_interior(0.5, 0.75))
}

///|
test "queue masks cannot suppress or delay a crossing" {
  let old = Engine::new({ ..test_bundle(), schema_version: 10, })
  let new = Engine::new(queue_bundle(masks=[[0, 0, 1, 1]]))
  let mut hits = 0
  for i, x in [35.0, 42.0, 49.0, 56.0, 63.0, 70.0] {
    let row = test_frame(i + 1, x)
    let a = old.apply(row)
    let b = new.apply(row)
    assert_eq(a.events.length(), b.events.length())
    for j, event in a.events {
      hits += 1
      let other = b.events[j]
      assert_eq(event.pts_us, other.pts_us)
      assert_eq(event.confirmed_pts_us, other.confirmed_pts_us)
      assert_eq(event.direction, other.direction)
      assert_eq(event.evidence_from_seq, other.evidence_from_seq)
      assert_eq(event.evidence_to_seq, other.evidence_to_seq)
    }
  }
  assert_eq(hits, 1)
}
