///|
fn review_frames(
  tracks : Array[(Int32, Array[Double])],
  left~ : Double = 40.0,
) -> String {
  let frames : Array[Json] = []
  for i = 0; i < tracks[0].1.length(); i = i + 1 {
    let targets : Array[Json] = tracks.map(track => {
      let bottom = track.1[i]
      {
        "track_id": track.0,
        "xyxy": [left, bottom - 20.0, left + 20.0, bottom],
      }
    })
    frames.push({ "frame_no": i + 1, "targets": targets })
  }
  let source : Json = {
    "camera_id": "gate",
    "session_id": "one",
    "fps": 25,
    "width": 100,
    "height": 100,
    "line": [0.1, 0.5, 0.9],
    "region": [0.1, 0.5, 0.9, 0.8],
    "frames": frames,
  }
  source.stringify()
}

///|
fn review_audit(
  contacts : Array[(Int64, String)],
  matched~ : Int32 = 0,
  start~ : Int64 = 0L,
  span~ : Int64 = 40_000L,
  rule~ : Int32 = 1,
  camera~ : String = "gate",
  session~ : String = "one",
) -> String raise {
  let refs : Array[@evaluation.ReferenceEvent] = contacts.map(contact => {
    camera_id: camera,
    session_id: session,
    rule_id: rule,
    pts_us: contact.0 + start,
    direction: contact.1,
  })
  let input = fixture(
    camera~,
    session~,
    start~,
    span~,
    truth=true,
    predict=matched == refs.length(),
  )
  guard input is Object(fields) else { fail("expected a fixture audit") }
  fields["baseline"] = @json.to_json(@evaluation.evaluate(refs, refs))
  fields["candidate"] = @json.to_json(
    @evaluation.evaluate(refs, refs[:matched].to_owned()),
  )
  input.stringify()
}

///|
fn invalid_misses(tracks : String, audit : String) -> Bool {
  try {
    ignore(review_misses(tracks, audit))
    false
  } catch {
    @engine.Invalid(_) => true
    _ => false
  }
}

///|
test "tied return events preserve source order and the absolute media clock" {
  let tracks = review_frames([(47, [49.0, 50.000001, 49.0])], left=0.0)
  let report = review_audit(
    [(40_000L, "right_to_left"), (40_000L, "left_to_right")],
    span=80_000L,
    start=5_000_000L,
  )
  assert_true(
    review_misses(tracks, report)
    is {
      "kind": "camera.misses",
      "schema_version": 1,
      "start_us": "5000000",
      "end_us": "5080000",
      "frame_count": 3,
      "reference_count": 2,
      "missing_count": 2,
      "ambiguous_count": 0,
      "ambiguous": [],
      "tracks": [
        {
          "track_id": 47,
          "events": [
            {
              "pts_us": "5040000",
              "direction": "right_to_left",
              "first_frame": 1,
              "last_frame": 2,
              "near_line_reversal": true,
              "side_clipped": true,
              ..
            },
            {
              "pts_us": "5040000",
              "direction": "left_to_right",
              "first_frame": 2,
              "last_frame": 3,
              "near_line_reversal": true,
              "side_clipped": true,
              ..
            },
          ],
          ..
        },
      ],
      ..
    },
  )
}

///|
test "partial misses in a simultaneous group cannot identify a particular source track" {
  let tracks = review_frames([(9, [60.0, 40.0]), (3, [60.0, 40.0])])
  let signature = (20_000L, "left_to_right")
  let contacts = [signature, signature]
  assert_true(
    review_misses(tracks, review_audit(contacts, matched=1))
    is {
      "missing_count": 1,
      "ambiguous_count": 1,
      "tracks": [],
      "ambiguous": [
        {
          "pts_us": "20000",
          "direction": "left_to_right",
          "missing_count": 1,
          "candidates": [
            {
              "track_id": 3,
              "side_clipped": false,
              "near_line_reversal": false,
              ..
            },
            { "track_id": 9, .. },
          ],
          ..
        },
      ],
      ..
    },
  )
  assert_true(
    review_misses(tracks, review_audit(contacts))
    is {
      "missing_count": 2,
      "ambiguous": [],
      "tracks": [{ "track_id": 3, .. }, { "track_id": 9, .. }],
      ..
    },
  )
  assert_true(
    review_misses(tracks, review_audit(contacts, matched=2))
    is { "missing_count": 0, "ambiguous": [], "tracks": [], .. },
  )
}

///|
test "reject mismatched scope, event multiplicity and stale verdict even when nothing is missing" {
  let tracks = review_frames([
    (2, [60.0, 40.0]),
    (1, [60.0, 40.0]),
    (3, [40.0, 60.0]),
  ])
  let up = (20_000L, "left_to_right")
  let down = (20_000L, "right_to_left")
  let truth = [up, up, down]
  for
    report in [
      review_audit([up, down, down], matched=3),
      review_audit([up, down], matched=2),
      review_audit([up, (20_001L, "left_to_right"), down], matched=3),
      review_audit(truth, matched=3, camera="other"),
      review_audit(truth, matched=3, session="other"),
      review_audit(truth, matched=3, span=80_000L),
      review_audit(truth, matched=3, rule=2),
    ] {
    assert_true(invalid_misses(tracks, report))
  }
  let audit = @json.parse(review_audit(truth, matched=3))
  guard audit is Object(fields) else { fail("expected audit") }
  fields["passed"] = Json::boolean(false)
  assert_true(invalid_misses(tracks, audit.stringify()))
}

///|
test "negative clips require a truly empty reference set" {
  let report = fixture(span=40_000L).stringify()
  assert_true(
    review_misses(review_frames([(1, [40.0, 44.0])]), report)
    is {
      "reference_count": 0,
      "missing_count": 0,
      "tracks": [],
      "ambiguous": [],
      ..
    },
  )
  assert_true(invalid_misses(review_frames([(1, [40.0, 60.0])]), report))
}
