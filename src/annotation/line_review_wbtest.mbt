///|
test "report the original line first and share one contact between adjacent flagged pairs" {
  let text = sample([49, 51, 49, 51]).stringify()
  let report = review_line(text)
  guard report
    is {
      "kind": "annotation.line_review",
      "schema_version": 1,
      "camera_id": "cam",
      "session_id": "run",
      "source_sha256": String(digest),
      "original_y": 0.5,
      "line": [0.1, 0.5, 0.9],
      "candidates": [
        {
          "offset_y": 0,
          "y": 0.5,
          "crossings": 3,
          "distinct_tracks": 1,
          "near_line_reversals": 2,
          "reversal_crossings": 3,
          "near_endpoint_crossings": 0,
          "side_clipped_crossings": 0,
          ..
        },
        { "offset_y": -0.01, "y": 0.49, "crossings": 0, .. },
        { "offset_y": 0.01, "y": 0.51, "crossings": 0, .. },
        { "offset_y": -0.02, "y": 0.48, "crossings": 0, .. },
        { "offset_y": 0.02, "y": 0.52, "crossings": 0, .. },
      ],
      ..
    } else {
    fail("unexpected parallel line counts")
  }
  assert_eq(digest, @engine.sha256_text(text))
  assert_true(
    annotate(text)
    is { "crossings": [_, _, _], "near_line_reversals": [_, _], .. },
  )
  assert_true(
    review_line(sample([49, 51, 49, 40, 49, 51, 49]).stringify())
    is {
      "candidates": [
        { "near_line_reversals": 2, "reversal_crossings": 4, .. },
        ..,
      ],
      ..
    },
  )
}

///|
test "count tracks separately when contacts have the same rounded timestamp" {
  let data = sample([49, 51, 49])
  guard data is { "frames": Array(frames), .. } else { fail("fixture") }
  for index, frame in frames {
    guard frame is { "targets": Array(labels), .. } else { fail("fixture") }
    let y = if index == 1 { 50.0000001 } else { 49.0 }
    labels[0] = { "track_id": 7, "xyxy": [1, 35, 19, y] }
    labels.push({ "track_id": 8, "xyxy": [81, 35, 99, y] })
  }
  assert_true(
    review_line(data.stringify())
    is {
      "candidates": [
        {
          "crossings": 4,
          "distinct_tracks": 2,
          "near_line_reversals": 2,
          "reversal_crossings": 4,
          "side_clipped_crossings": 4,
          "near_endpoint_crossings": 4,
          ..
        },
        ..,
      ],
      ..
    },
  )
}

///|
test "interpolate the width at contact and distinguish clipping from endpoint proximity" {
  let data = sample([45, 55])
  guard data
    is {
      "frames": [{ "targets": Array(a), .. }, { "targets": Array(b), .. }],
      ..
    } else {
    fail("fixture")
  }
  // At the intersection, centre x=13 and width=24. The left endpoint is at 10.
  a[0] = { "track_id": 7, "xyxy": [2, 30, 18, 45] }
  b[0] = { "track_id": 7, "xyxy": [0, 30, 32, 55] }
  assert_true(
    review_line(data.stringify())
    is {
      "candidates": [
        {
          "crossings": 1,
          "near_endpoint_crossings": 1,
          "side_clipped_crossings": 1,
          ..
        },
        _,
        {
          "crossings": 1,
          "near_endpoint_crossings": 0,
          "side_clipped_crossings": 1,
          ..
        },
        ..,
      ],
      ..
    },
  )
  assert_true(
    review_line(sample([45, 55], x=9).stringify())
    is { "candidates": [{ "crossings": 0, "distinct_tracks": 0, .. }, ..], .. },
  )
}

///|
test "skip lines outside the frame and preserve exact touches on shifted lines" {
  let data = sample([27, 28, 27])
  guard data is Object(fields) else { fail("fixture") }
  for y in [0.0, 1.0] {
    fields["line"] = [0.1, y, 0.9]
    assert_true(
      review_line(data.stringify()) is { "candidates": [_, _, _], .. },
    )
  }
  fields["line"] = [0.1, 0.29, 0.9]
  assert_true(
    review_line(data.stringify())
    is { "candidates": [_, { "y": 0.28, "crossings": 0, .. }, ..], .. },
  )
}

///|
test "line review follows the annotation gap rule and rejects invalid timelines" {
  for ys in [[48, 0, 52], [48, 0, 0, 52], [49, 50, 51], [49, 50, 49]] {
    let text = sample(ys).stringify()
    guard annotate(text)
      is { "crossings": Array(hits), "near_line_reversals": Array(flags), .. } else {
      fail("fixture")
    }
    guard review_line(text)
      is {
        "candidates": [
          {
            "crossings": Number(total, ..),
            "near_line_reversals": Number(pairs, ..),
            ..
          },
          ..,
        ],
        ..
      } else {
      fail("missing original line")
    }
    assert_eq(total, hits.length().to_double())
    assert_eq(pairs, flags.length().to_double())
  }
  try review_line(sample([50]).stringify()) catch {
    @engine.Invalid(_) => ()
    e => raise e
  } noraise {
    _ => fail("accepted incomplete timeline")
  }
}
