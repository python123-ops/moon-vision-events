///|
fn review_sample(
  ys : Array[Int32],
  witnesses : Array[Json],
  x~ : Int32 = 50,
  fps~ : Int32 = 25,
) -> Json raise {
  let document = sample(ys, x~, fps~)
  if document is { "frames": [{ "targets": Array(targets), .. }, ..], .. } {
    for witness in witnesses {
      targets.push(witness)
    }
  }
  annotate(document.stringify())
}

///|
test "an interrupted label bounds a review interval, never a synthetic count" {
  let report = review_sample([48, 0, 0, 52], [])
  assert_true(
    report
    is {
      "crossings": [],
      "occupancy": [
        { "occupied": false, .. },
        { "occupied": false, .. },
        { "occupied": false, .. },
      ],
      "occlusion_review": {
        "interruption_count": 1,
        "crossing_review_count": 1,
        "with_overlap": 0,
        "interruptions": [
          {
            "track_id": 7,
            "reason": "label_gap_only",
            "first_missing_us": 40000,
            "missing_frames": 2,
            "line_status": "review_opposite_sides",
            "before": {
              "frame_no": 1,
              "pts_us": 0,
              "anchor_px": [50, 48],
              "overlap": Null,
              ..
            },
            "after": {
              "frame_no": 4,
              "pts_us": 120000,
              "anchor_px": [50, 52],
              "overlap": Null,
              ..
            },
            ..
          },
        ],
        ..
      },
      ..
    },
  )
}

///|
test "a single missing label with an existing contact is not a missed crossing" {
  let report = review_sample([48, 0, 52], [])
  assert_true(
    report
    is {
      "crossings": [{ "pts_us": 40000, .. }],
      "occlusion_review": {
        "already_counted": 1,
        "crossing_review_count": 0,
        "interruptions": [{ "line_status": "already_counted", .. }],
        ..
      },
      ..
    },
  )
}

///|
test "a lower foreground cue needs at least a quarter of the target" {
  let full : Json = { "track_id": 8, "xyxy": [45, 32, 55, 48] }
  let weak : Json = { "track_id": 9, "xyxy": [45, 45, 55, 60] }
  let lower : Json = { "track_id": 10, "xyxy": [45, 44, 55, 60] }
  let touch : Json = { "track_id": 11, "xyxy": [55, 30, 65, 60] }
  for group in [[full, weak], [weak]] {
    let report = review_sample([48, 0, 48], group)
    assert_true(
      report
      is {
        "occlusion_review": {
          "with_overlap": 1,
          "possible_foreground": 0,
          "interruptions": [
            { "reason": "box_overlap", "line_status": "same_side", .. },
          ],
          ..
        },
        ..
      },
    )
  }
  assert_true(
    review_sample([48, 0, 48], [touch])
    is { "occlusion_review": { "with_overlap": 0, .. }, .. },
  )
  for group in [[lower, full], [full, lower]] {
    let result = review_sample([48, 0, 0, 52], group)
    assert_true(
      result
      is {
        "crossings": [],
        "occlusion_review": {
          "possible_foreground": 1,
          "interruptions": [
            {
              "reason": "possible_foreground",
              "before": {
                "overlap": {
                  "track_id": 10,
                  "target_coverage": 0.25,
                  "lower_bottom": true,
                  ..
                },
                ..
              },
              ..
            },
          ],
          ..
        },
        ..
      },
    )
  }
}

///|
test "only review bounded gaps and strictly opposite sides in the segment" {
  let long = review_sample([48, 0, 0, 0, 52], [], fps=2)
  assert_true(
    long is { "occlusion_review": { "interruption_count": 0, .. }, .. },
  )
  let outside = review_sample([48, 0, 0, 52], [], fps=2, x=8)
  assert_true(
    outside
    is {
      "occlusion_review": {
        "crossing_review_count": 0,
        "interruptions": [{ "line_status": "outside_segment", .. }],
        ..
      },
      ..
    },
  )
  let online = review_sample([48, 0, 0, 50], [])
  assert_true(
    online
    is {
      "occlusion_review": {
        "crossing_review_count": 0,
        "interruptions": [{ "line_status": "on_line", .. }],
        ..
      },
      ..
    },
  )
}
