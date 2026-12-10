///|
fn test_bundle() -> Bundle {
  {
    schema_version: 1,
    model_sha256: sha256_text("fixture"),
    minimum_score: 0.1,
    stable_frames: 2,
    max_gap_us: 700_000L,
    window_us: 1_000_000L,
    cameras: [
      {
        id: "gate",
        lines: [{ id: 1, start: [0.5, 0.2], end: [0.5, 0.8], }],
        regions: [
          { id: 1, vertices: [[0.2, 0.2], [0.8, 0.2], [0.8, 0.9], [0.2, 0.9]], },
        ],
      },
    ],
  }
}

///|
test "an explicit discontinuity preserves the input sequence watermark" {
  let camera = Engine::new(test_bundle())
  let first = test_frame(1, 40.0)
  ignore(camera.apply(first))
  ignore(
    camera.interrupt({
      schema_version: 1,
      camera_id: "gate",
      session_id: "clip",
      reason: "stream_lost",
    }),
  )
  try camera.apply(first) catch {
    Invalid(_) => ()
    error => raise error
  } noraise {
    _ => fail("an explicit gap must not admit a duplicated frame")
  }
  ignore(camera.apply(test_frame(2, 44.0)))
}

///|
fn test_frame(
  seq : Int32,
  x : Double,
  bottom~ : Double = 55.0,
) -> DetectionFrame {
  {
    schema_version: 1,
    camera_id: "gate",
    session_id: "clip",
    seq,
    pts_us: (seq.to_int64() - 1L) * 100_000L,
    width: 100,
    height: 100,
    model_sha256: sha256_text("fixture"),
    detections: [
      {
        xyxy: [x - 15.0, bottom - 30.0, x + 15.0, bottom],
        score: 0.9,
        class_id: 1,
      },
    ],
  }
}

///|
test "finite directed segment, deterministic ID, and occupancy time" {
  let config = test_bundle()
  let runtime = Engine::new(config)
  let second = Engine::new(config)
  let events = []
  let mut region_duration = 0L
  for sequence, x in [36.0, 40.0, 44.0, 48.0, 52.0, 56.0, 60.0] {
    let frame = test_frame(sequence + 1, x)
    let result = runtime.apply(frame)
    let duplicate = second.apply(frame)
    assert_eq(result.events.length(), duplicate.events.length())
    for i, event in result.events {
      assert_eq(event.event_id, duplicate.events[i].event_id)
      events.push(event)
    }
    for slice in result.occupancy {
      assert_eq(slice.observed_us, 100_000L)
      region_duration += slice.occupied_us
    }
  }
  assert_eq(events.length(), 1)
  let event = events[0]
  assert_eq(event.direction, "left_to_right")
  assert_eq(event.pts_us, 350_000L)
  assert_eq(event.confirmed_pts_us, 500_000L)
  assert_eq(event.evidence_from_seq, 4)
  assert_eq(event.evidence_to_seq, 6)
  assert_true(region_duration > 0L)
}

///|
test "crossings beyond finite endpoints and across gaps are suppressed" {
  let runtime = Engine::new(test_bundle())
  for sequence, x in [36.0, 40.0, 44.0, 48.0, 52.0, 56.0, 60.0] {
    let result = runtime.apply(test_frame(sequence + 1, x, bottom=95.0))
    assert_eq(result.events.length(), 0)
  }
  let runtime = Engine::new(test_bundle())
  ignore(runtime.apply(test_frame(1, 40.0)))
  ignore(runtime.apply(test_frame(2, 44.0)))
  let resumed = runtime.apply(test_frame(4, 56.0))
  assert_true(resumed.gap is Some({ reason: "missing_frames", .. }))
  assert_eq(resumed.occupancy.length(), 0)
  assert_eq(resumed.events.length(), 0)
  assert_eq(runtime.apply(test_frame(5, 60.0)).events.length(), 0)
}
