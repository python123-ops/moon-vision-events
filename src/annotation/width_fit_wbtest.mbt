///|
fn vehicles() -> Json {
  let frames : Array[Json] = []
  for index in 1..<=6 {
    let targets : Array[Json] = [
      { "track_id": 1, "xyxy": [20, 10, 46, 50] },
      { "track_id": 2, "xyxy": [40, 10, 70, 50] },
      { "track_id": 4, "xyxy": [1, 15, 20, 50] },
      { "track_id": 5, "xyxy": [93, 15, 97, 50] },
      { "track_id": 6, "xyxy": [23, 15, 26, 60] },
    ]
    if index <= 3 {
      let right = if index == 1 { 63 } else { 80 }
      targets.push({ "track_id": 3, "xyxy": [60, 10, right, 50] })
    }
    if index == 1 {
      targets.push({ "track_id": 7, "xyxy": [60, 10, 62, 50] })
    }
    frames.push({ "frame_no": index, "targets": targets })
  }
  {
    "camera_id": "gate",
    "session_id": "one",
    "width": 100,
    "height": 100,
    "fps": 25,
    "line": [0.1, 0.5, 0.9],
    "region": [0.1, 0.5, 0.9, 0.9],
    "frames": frames,
  }
}

///|
test "width fit weights tracks individually and ignores edge crops and short traces" {
  let input = vehicles().stringify()
  let report = fit_width(input)
  guard report
    is {
      "width_filter": {
        "min_width_at_bottom": Number(floor, ..),
        "horizon_y": 0,
        ..
      },
      "min_width_at_line_px": Number(pixels, ..),
      "narrowest_median": 0.4,
      "eligible_tracks": 3,
      "eligible_boxes": 15,
      "clipped_boxes": 6,
      "short_tracks": 1,
      "reason": "ready_for_audit",
      "source_sha256": String(digest),
      ..
    } else {
    fail("width calibration evidence is incomplete")
  }
  assert_true((floor - 0.4 * 2.0 / 3.0).abs() < 1.0e-12)
  assert_true((pixels - 40.0 / 3.0).abs() < 1.0e-12)
  assert_eq(digest, @engine.sha256_text(input))
  assert_eq(track_median([0.01, 0.4, 0.2, 0.8]), (0.2 + 0.4) / 2.0)
}

///|
test "the calibration band includes both limits and excludes the next pixel" {
  let input = sample([29, 30, 40, 40, 41])
  guard input is Object(fields) else { fail("fixture") }
  fields["line"] = [0.1, 0.35, 0.9]
  assert_true(fit_width(input.stringify()) is { "eligible_boxes": 3, .. })
}

///|
test "no proposal for an empty band or one prolonged stop" {
  for trace in [[0, 0, 0], Array::make(100, 50)] {
    assert_true(
      fit_width(sample(trace).stringify())
      is {
        "reason": "insufficient_tracks",
        "min_width_at_line_px": Null,
        "width_filter": Null,
        ..
      },
    )
  }
}

///|
test "width calibration requires the same validated consecutive annotation timeline" {
  let bad = vehicles()
  guard bad is { "frames": [Object(first), ..], .. } else { fail("fixture") }
  first["frame_no"] = 2
  try fit_width(bad.stringify()) catch {
    @engine.Invalid(_) => ()
    err => raise err
  } noraise {
    _ => fail("non-consecutive frames must fail calibration")
  }
}
