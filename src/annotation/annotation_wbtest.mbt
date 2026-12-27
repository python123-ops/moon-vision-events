///|
fn sample(ys : Array[Int32], x~ : Int32 = 50, fps~ : Int32 = 25) -> Json {
  let frames : Array[Json] = []
  for index, y in ys {
    let targets : Array[Json] = []
    if y != 0 {
      targets.push({ "track_id": 7, "xyxy": [x - 5, y - 16, x + 5, y] })
    }
    frames.push({ "frame_no": index + 1, "targets": targets })
  }
  {
    "camera_id": "cam",
    "session_id": "run",
    "width": 100,
    "height": 100,
    "fps": fps,
    "line": [0.1, 0.5, 0.9],
    "region": [0.1, 0.5, 0.9, 0.8],
    "frames": frames,
  }
}

///|
test "interpolate at a finite horizontal segment, including the endpoints" {
  let trace = [45, 50, 65, 45]
  for x in [10, 90] {
    let report = annotate(sample(trace, x~).stringify())
    assert_true(
      report
      is {
        "crossings": [
          {
            "camera_id": "cam",
            "session_id": "run",
            "direction": "right_to_left",
            "pts_us": 20000,
            ..
          },
          { "direction": "left_to_right", "pts_us": 110000, .. },
        ],
        "near_line_reversals": [],
        "occupancy": [
          { "occupied": false, .. },
          { "occupied": false, .. },
          { "occupied": false, .. },
        ],
        ..
      },
    )
  }
  for x in [9, 91] {
    assert_true(
      annotate(sample(trace, x~).stringify()) is { "crossings": [], .. },
    )
  }
}

///|
test "never extrapolate the final box or accumulate timestamp rounding" {
  let report = annotate(sample([60, 80, 0, 55], fps=30).stringify())
  assert_true(
    report
    is {
      "occupancy": [
        { "occupied": true, "start_us": 0, "end_us": 33333, .. },
        { "occupied": false, "start_us": 33333, "end_us": 66667, .. },
        { "occupied": false, "start_us": 66667, "end_us": 100000, .. },
      ],
      ..
    },
  )
  assert_eq(nearest(10.5), 10.0)
  assert_eq(nearest(11.5), 12.0)
}

///|
test "reversal flags are diagnostic and require a continuous excursion" {
  let result = annotate(sample([49, 51, 49]).stringify())
  assert_true(
    result
    is {
      "crossings": [_, _],
      "near_line_reversals": [
        {
          "track_id": 7,
          "first_us": 20000,
          "return_us": 60000,
          "max_distance_px": 1,
          ..
        },
      ],
      ..
    },
  )
  for trace in [[49, 51, 0, 51, 49], [49, 55, 49]] {
    let report = annotate(sample(trace).stringify())
    assert_true(
      report is { "crossings": [_, _], "near_line_reversals": [], .. },
    )
  }
  let slow = annotate(sample([49, 51, 51, 49], fps=1).stringify())
  assert_true(slow is { "crossings": [_, _], "near_line_reversals": [], .. })
}

///|
test "a track may bridge one unobserved sample but never two" {
  assert_true(
    annotate(sample([48, 0, 52]).stringify())
    is { "crossings": [{ "pts_us": 40000, .. }], .. },
  )
  assert_true(
    annotate(sample([48, 0, 0, 52]).stringify()) is { "crossings": [], .. },
  )
}

///|
test "validate source continuity, geometry, and identity even on the line" {
  let duplicate = sample([50, 51])
  let gap = sample([50, 51])
  if duplicate is { "frames": [{ "targets": Array(items), .. }, ..], .. } {
    items.push(items[0])
  }
  if gap is { "frames": [_, Object(fields)], .. } {
    fields["frame_no"] = 3
  }
  for
    item in [
      duplicate,
      gap,
      sample([50]),
      sample([50, 101]),
      sample([50, 51], fps=0),
    ] {
    try annotate(item.stringify()) catch {
      @engine.Invalid(_) => ()
      e => raise e
    } noraise {
      _ => fail("accepted malformed manual annotation")
    }
  }
}
