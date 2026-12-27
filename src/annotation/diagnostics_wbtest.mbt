///|
fn detected_box(y : Int32, x~ : Int32 = 50) -> @engine.Detection {
  {
    xyxy: [
      (x - 5).to_double(),
      (y - 16).to_double(),
      (x + 5).to_double(),
      y.to_double(),
    ],
    class_id: 2,
    score: 0.8,
  }
}

///|
fn detection_row(
  seq : Int32,
  pts : Int32,
  boxes : Array[@engine.Detection],
) -> Json {
  {
    "kind": "frame",
    "schema_version": 1,
    "camera_id": "cam",
    "session_id": "run",
    "width": 100,
    "height": 100,
    "seq": seq,
    "pts_us": pts,
    "model_sha256": @engine.sha256_text("model"),
    "detections": boxes,
  }
}

///|
fn recording(
  ys : Array[Int32],
  step~ : Int32 = 40000,
  x~ : Int32 = 50,
) -> String {
  let rows = []
  for i, y in ys {
    let boxes = if y == 0 { [] } else { [detected_box(y, x~)] }
    rows.push(detection_row(i + 1, i * step, boxes).stringify())
  }
  rows.join("\r\n")
}

///|
test "one-to-one matching uses IoU first and deterministic ties" {
  let full = detected_box(50)
  let half : @engine.Detection = {
    ..full,
    xyxy: [45, 34, 50, 50],
    score: 0.99,
  }
  let small : @engine.Detection = { ..full, xyxy: [45, 34, 49.9, 50], }
  let a : Label = { track_id: 1, xyxy: full.xyxy, }
  let b : Label = { track_id: 2, xyxy: full.xyxy, }
  assert_true(assign_boxes([a], [small]).is_empty())
  assert_eq(assign_boxes([a], [half]).get(1), Some(0))
  assert_eq(assign_boxes([a], [half, full]).get(1), Some(1))
  let high : @engine.Detection = { ..full, score: 0.91, }
  let matched = assign_boxes([b, a], [full, high, high])
  assert_eq(matched.get(1), Some(1))
  assert_eq(matched.get(2), Some(2))
  let shared = assign_boxes([b, a], [full])
  assert_eq(shared.length(), 1)
  assert_eq(shared.get(1), Some(0))
}

///|
test "multiple missed samples yield a single break with strongest overlap" {
  let labels = sample([44, 50, 55, 60])
  if labels is { "frames": [_, _, { "targets": Array(items), .. }, _], .. } {
    items.push({ "track_id": 4, "xyxy": [45, 39, 55, 55] })
    items.push({ "track_id": 3, "xyxy": [50, 47, 60, 60] })
  }
  let result = diagnose(labels.stringify(), recording([44, 0, 0, 60]))
  assert_true(
    result
    is {
      "matched_boxes": 2,
      "missed_boxes": 4,
      "unmatched_detections": 0,
      "interruptions": 1,
      "near_line": 1,
      "possible_foreground": 1,
      "near_line_and_possible_foreground": 1,
      "with_overlap": 1,
      "interruption_examples": [
        {
          "track_id": 7,
          "missed_samples": 2,
          "before_frame": 1,
          "after_frame": 4,
          "first_missed_frame": 2,
          "last_missed_frame": 3,
          "witness": {
            "frame_no": 3,
            "pts_us": 80000,
            "overlap": { "track_id": 3, "target_coverage": 0.25, .. },
            ..
          },
          ..
        },
      ],
      ..
    },
  )
}

///|
test "sampling leaves unobserved boxes unscored but a source label gap ends a trace" {
  let rows = recording([40, 0, 60], step=80000)
  let valid = diagnose(sample([40, 45, 50, 55, 60]).stringify(), rows)
  assert_true(
    valid
    is {
      "source_frames": 5,
      "sampled_frames": 3,
      "matched_boxes": 2,
      "missed_boxes": 1,
      "interruptions": 1,
      "with_overlap": 0,
      "near_line": 1,
      ..
    },
  )
  for ys in [[40, 0, 50, 55, 60], [40, 45, 50, 0, 60], [40, 45, 0, 55, 60]] {
    let result = diagnose(sample(ys).stringify(), rows)
    assert_true(
      result is { "interruptions": 0, "interruption_examples": [], .. },
    )
  }
}

///|
test "require two observed endpoints no more than one second apart" {
  let labels = sample([40, 50, 60], fps=2).stringify()
  for ys in [[0, 0, 60], [40, 0, 0], [0, 50, 0], [40, 50, 60]] {
    assert_true(
      diagnose(labels, recording(ys, step=500000)) is { "interruptions": 0, .. },
    )
  }
  let rows = recording([40, 0, 60], step=500000)
  assert_true(diagnose(labels, rows) is { "interruptions": 1, .. })
  let longer = sample([40, 45, 50, 60], fps=2)
  assert_true(
    diagnose(longer.stringify(), recording([40, 0, 0, 60], step=500000))
    is { "interruptions": 0, "missed_boxes": 2, .. },
  )
}

///|
test "line review respects finite endpoints, not the horizontal extension" {
  for x in [9, 10, 90, 91] {
    let result = diagnose(
      sample([40, 50, 60], x~).stringify(),
      recording([40, 0, 60], x~),
    )
    assert_eq(result is { "near_line": 1, .. }, x == 10 || x == 90)
  }
}

///|
test "a box across a region edge can match and still merit review" {
  let labels = sample([50, 80, 65])
  let first = detection_row(1, 0, [detected_box(51), detected_box(60, x=15)])
  let second = detection_row(2, 40000, [detected_box(80)])
  let third = detection_row(3, 80000, [detected_box(65)])
  let rows = [first, second, third].map(row => row.stringify()).join("\n")
  assert_true(
    diagnose(labels.stringify(), rows)
    is {
      "matched_boxes": 3,
      "unmatched_detections": 1,
      "empty_region_frames": 2,
      "empty_region_with_detection_frames": 1,
      "empty_region_examples": [{ "frame_no": 1, "seq": 1, "pts_us": 0, .. }],
      ..
    },
  )
}

///|
test "cap evidence without truncating diagnostics" {
  let ys = Array::make(45, 40)
  let values = Array::makei(45, i => if i % 2 == 0 { 40 } else { 65 })
  let report = diagnose(sample(ys).stringify(), recording(values))
  guard report
    is {
      "interruptions": 22,
      "empty_region_with_detection_frames": 22,
      "interruption_examples": Array(gaps),
      "empty_region_examples": Array(empties),
      ..
    } else {
    fail("missing aggregate counts")
  }
  assert_eq(gaps.length(), 20)
  assert_eq(empties.length(), 20)
}

///|
test "reject unrelated recordings, discontinuities and non-source timestamps" {
  let labels = sample([40, 50, 60]).stringify()
  let first = detection_row(1, 0, []).stringify() + "\n"
  let invalid = ["", " \r\n", first + "{}", first + first]
  for pts in [0, 39999, 40001, 120000] {
    invalid.push(first + detection_row(2, pts, []).stringify())
  }
  let gap : Json = {
    "kind": "gap",
    "schema_version": 1,
    "camera_id": "cam",
    "session_id": "run",
    "reason": "disconnect",
  }
  invalid.push(first + gap.stringify())
  let changes : Map[String, Json] = {
    "camera_id": "elsewhere",
    "session_id": "other",
    "seq": 3,
    "width": 120,
    "height": 200,
    "model_sha256": Json::string(@engine.sha256_text("second")),
  }
  for key, value in changes {
    let row = detection_row(2, 40000, [])
    if row is Object(fields) {
      fields[key] = value
    }
    invalid.push(first + row.stringify())
  }
  for rows in invalid {
    try diagnose(labels, rows) catch {
      @engine.Invalid(_) => ()
      e => raise e
    } noraise {
      _ => fail("diagnosed invalid recording")
    }
  }
}

///|
test "align a rounded fractional frame period without cumulative drift" {
  let labels = sample([40, 50, 60], fps=30)
  let rows = [
    detection_row(1, 0, [detected_box(40)]),
    detection_row(2, 33333, []),
    detection_row(3, 66667, [detected_box(60)]),
  ]
  let result = diagnose(
    labels.stringify(),
    rows.map(r => r.stringify()).join("\n"),
  )
  assert_true(result is { "matched_boxes": 2, "interruptions": 1, .. })
}
