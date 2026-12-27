///|
fn width_bundle() -> Bundle {
  let base = queue_bundle()
  let original = base.cameras[0]
  let filter : WidthFilter = { min_width_at_bottom: 0.4, horizon_y: 0.0, }
  {
    ..base,
    schema_version: 13,
    cameras: [
      { ..original, width_filter: Some(filter), },
      { ..original, id: "unfiltered", },
    ],
  }
}

///|
test "retain exact pixel widths at non-binary fractions of the image" {
  let rule : WidthFilter = { min_width_at_bottom: 0.25, horizon_y: 0.0, }
  assert_true(rule.accepts(100, 100, 14.0, 56.0))
  assert_false(rule.accepts(100, 100, 13.9999, 56.0))
}

///|
test "width thresholds scale by frame width and depth, including exact boundaries" {
  let rule : WidthFilter = { min_width_at_bottom: 0.25, horizon_y: 0.25, }
  for scale in [1, 3] {
    let w = scale * 400
    let h = scale * 200
    let k = scale.to_double()
    assert_true(rule.accepts(w, h, 1.0, 20.0 * k))
    assert_true(rule.accepts(w, h, 1.0, 50.0 * k))
    assert_true(rule.accepts(w, h, 50.0 * k, 125.0 * k))
    assert_false(rule.accepts(w, h, 49.99 * k, 125.0 * k))
    assert_true(rule.accepts(w, h, 100.0 * k, 200.0 * k))
    assert_false(rule.accepts(w, h, 99.0 * k, 200.0 * k))
  }
}

///|
test "width policy is isolated by camera and removed boxes cannot seed tracks or a queue hold" {
  let bundle = width_bundle()
  let runtime = Engine::new(bundle)
  let totals = [0, 0]
  for i, x in [36.0, 40.0, 44.0, 48.0, 52.0, 56.0, 60.0] {
    let frame = test_frame(i + 1, x)
    let box = frame.detections[0].xyxy
    box[0] = x - 8.0
    box[2] = x + 8.0
    let screened = runtime.apply(frame)
    let regular = runtime.apply({ ..frame, camera_id: "unfiltered", })
    totals[0] += screened.events.length()
    totals[1] += regular.events.length()
    assert_eq(screened.width_rejected, 1)
    assert_eq(regular.width_rejected, 0)
    assert_true(screened.gap is None)
    assert_eq(frame.detections.length(), 1)
    if i > 0 {
      assert_eq(screened.occupancy.length(), 2)
      for slice in screened.occupancy {
        assert_eq(slice.observed_us, 100_000L)
        assert_eq(slice.vehicle_us, 0L)
      }
    }
    if i == 6 {
      assert_eq(regular.occupancy[0].peak, 1)
    }
  }
  assert_eq(totals, [0, 1])
  assert_eq(runtime.apply(queue_empty(8)).occupancy[0].peak, 0)
}

///|
test "a rejected sample breaks crossing evidence and confidence filtering precedes width filtering" {
  let runtime = Engine::new(width_bundle())
  for i, x in [36.0, 40.0, 44.0, 48.0, 52.0, 56.0, 60.0] {
    let frame = test_frame(i + 1, x)
    if i == 3 {
      frame.detections[0].xyxy[2] = x
      frame.detections.push({ ..frame.detections[0], score: 0.05, })
    }
    let r = runtime.apply(frame)
    assert_eq(r.width_rejected, if i == 3 { 1 } else { 0 })
    assert_true(r.events.is_empty())
  }
  let invalid = test_frame(8, 50.0)
  invalid.detections[0].xyxy[2] = 34.0
  try runtime.apply(invalid) catch {
    Invalid(_) => ()
    err => raise err
  } noraise {
    _ => fail("screening must not hide invalid boxes")
  }
  assert_eq(runtime.apply(test_frame(8, 60.0)).width_rejected, 0)
}

///|
test "reject invalid or misplaced camera policies and retain v12 JSON identities" {
  let config = width_bundle()
  let id = parse_bundle(config.to_json().stringify()).id()
  assert_eq(config.id(), id)
  let old = { ..config, schema_version: 12, }
  try Engine::new(old) catch {
    Invalid(_) => ()
    err => raise err
  } noraise {
    _ => fail("older engines cannot accept width_filter")
  }
  let invalid : Array[Json] = [
    @json.null,
    {},
    { "horizon_y": 0, "min_width_at_bottom": 0 },
    { "horizon_y": 1, "min_width_at_bottom": 0.4 },
    { "horizon_y": -0.1, "min_width_at_bottom": 0.4 },
    { "horizon_y": 0, "min_width_at_bottom": 1.1 },
    { "horizon_y": 0, "min_width_at_bottom": "0.4" },
    { "horizon_y": 0, "min_width_at_bottom": 0.4, "extra": true },
  ]
  for value in invalid {
    let input = config.to_json()
    guard input is { "cameras": [Object(camera), ..], .. } else {
      fail("fixture")
    }
    camera["width_filter"] = value
    try parse_bundle(input.stringify()) catch {
      _ => ()
    } noraise {
      _ => fail("malformed width policy")
    }
  }
  let typo = config.to_json()
  guard typo is { "cameras": [_, Object(camera)], .. } else { fail("fixture") }
  camera["width_filters"] = {}
  try parse_bundle(typo.stringify()) catch {
    Invalid(_) => ()
    err => raise err
  } noraise {
    _ => fail("unexpected camera field")
  }
  let bare = queue_bundle()
  let v12 = { ..bare, schema_version: 12, }
  assert_eq(parse_bundle(v12.to_json().stringify()).id(), v12.id())
  assert_true(v12.id() != { ..v12, schema_version: 13, }.id())
}
