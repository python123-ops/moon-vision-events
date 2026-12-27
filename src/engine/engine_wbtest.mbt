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
        width_filter: None,
        lines: [{ id: 1, start: [0.5, 0.2], end: [0.5, 0.8], }],
        regions: [
          {
            id: 1,
            vertices: [[0.2, 0.2], [0.8, 0.2], [0.8, 0.9], [0.2, 0.9]],
            motion: None,
            queue: None,
          },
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
  score~ : Double = 0.9,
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
      { xyxy: [x - 15.0, bottom - 30.0, x + 15.0, bottom], score, class_id: 1, },
    ],
  }
}

///|
fn finite_crossings(
  observations : Array[(Double, Double)],
  score~ : Double = 0.9,
) -> Array[VisionEvent] raise {
  let runtime = Engine::new({ ..test_bundle(), schema_version: 2, })
  let events = []
  for index, observation in observations {
    let (x, bottom) = observation
    let result = runtime.apply(test_frame(index + 1, x, bottom~, score~))
    events.push_iter(result.events.iter())
  }
  events
}

///|
test "v2 uses the observed contact point on the finite line" {
  let outside = finite_crossings([
    (36.0, 78.0),
    (40.0, 78.0),
    (45.0, 79.0),
    (50.0, 81.0),
    (55.0, 79.0),
    (60.0, 78.0),
    (63.0, 77.0),
  ])
  assert_eq(outside.length(), 0)
  let along = finite_crossings([
    (37.0, 82.0),
    (41.0, 82.0),
    (45.0, 82.0),
    (50.0, 82.0),
    (50.0, 78.0),
    (54.0, 77.0),
    (57.0, 77.0),
  ])
  assert_eq(along.length(), 1)
  assert_eq(along[0].evidence_from_seq, 3)
  assert_eq(along[0].evidence_to_seq, 7)
  assert_true((along[0].pts_us - 350_000L).abs() <= 1L)
}

///|
test "v2 counts destination observations through a neutral boundary sample" {
  let events = finite_crossings(
    [36.0, 40.0, 44.0, 48.0, 52.0, 50.0, 54.0, 58.0].map(x => (x, 55.0)),
  )
  assert_eq(events.length(), 1)
  let event = events[0]
  assert_eq(event.pts_us, 350_000L)
  assert_eq(event.confirmed_pts_us, 600_000L)
  assert_eq(event.evidence_from_seq, 4)
  assert_eq(event.evidence_to_seq, 7)
  assert_eq(event.schema_version, 1)
  assert_true(event.bundle_id != test_bundle().id())
}

///|
test "v2 accepts a short observed approach and suppresses an unconfirmed bounce" {
  let events = finite_crossings([48.0, 52.0, 56.0].map(x => (x, 55.0)))
  assert_eq(events.length(), 1)
  assert_eq(events[0].evidence_from_seq, 1)
  assert_eq(events[0].direction, "left_to_right")
  let bounce = finite_crossings(
    [45.0, 54.0, 47.0, 45.0, 43.0].map(x => (x, 55.0)),
  )
  assert_eq(bounce.length(), 0)
}

///|
test "v2 retains identity for geometrically matched lower confidence boxes" {
  let events = finite_crossings(
    [25.0, 34.0, 43.0, 52.0, 61.0, 70.0].map(x => (x, 55.0)),
    score=0.30,
  )
  assert_eq(events.length(), 1)
  assert_eq(events[0].track_id, 1)
  assert_eq(events[0].evidence_from_seq, 3)
  assert_eq(events[0].evidence_to_seq, 5)
}

///|
test "v2 does not interpolate across missing detections or source frames" {
  let config = { ..test_bundle(), schema_version: 2, }
  let signal = Engine::new(config)
  let detection = Engine::new(config)
  for runtime in [signal, detection] {
    ignore(runtime.apply(test_frame(1, 44.0)))
    ignore(runtime.apply(test_frame(2, 48.0)))
  }
  ignore(detection.apply({ ..test_frame(3, 50.0), detections: [], }))
  let restored = signal.apply(test_frame(4, 52.0))
  let visible = detection.apply(test_frame(4, 52.0))
  assert_true(restored.gap is Some(_))
  assert_true(visible.gap is None)
  assert_eq(restored.events.length(), 0)
  assert_eq(visible.events.length(), 0)
  for runtime in [signal, detection] {
    assert_eq(runtime.apply(test_frame(5, 55.0)).events.length(), 0)
    assert_eq(runtime.apply(test_frame(6, 58.0)).events.length(), 0)
  }
}

///|
test "v3 applies the same dwell at 5 and 25 fps" {
  for sample in [(200_000L, 600_000L), (40_000L, 560_000L)] {
    let (interval_us, confirmation_us) = sample
    let runtime = Engine::new({ ..test_bundle(), schema_version: 3, })
    let events = []
    for index in 0..<21 {
      let pts_us = index.to_int64() * interval_us
      if pts_us > 800_000L {
        break
      }
      let x = 44.0 + pts_us.to_double() / 50_000.0
      let result = runtime.apply({ ..test_frame(index + 1, x), pts_us, })
      events.push_iter(result.events.iter())
    }
    assert_eq(events.length(), 1)
    assert_true((events[0].pts_us - 300_000L).abs() <= 1L)
    assert_eq(events[0].confirmed_pts_us, confirmation_us)
  }
}

///|
test "v3 suppresses near-line jitter and brief excursions" {
  let runtime = Engine::new({ ..test_bundle(), schema_version: 3, })
  let observations = [
    44.0, 49.5, 50.5, 50.5, 50.6, 50.6, 50.4, 50.4, 50.4, 49.5, 49.4, 53.0, 53.2,
    53.1, 48.0, 47.0, 54.0, 55.0, 56.0, 57.0, 58.0, 59.0,
  ]
  for i, x in observations {
    let result = runtime.apply({
      ..test_frame(i + 1, x),
      pts_us: i.to_int64() * 40_000L,
    })
    if i == observations.length() - 1 {
      assert_eq(result.events.length(), 1)
      assert_eq(result.events[0].direction, "left_to_right")
      assert_eq(result.events[0].confirmed_pts_us, 840_000L)
    } else {
      assert_eq(result.events.length(), 0)
    }
  }
}

///|
test "v3 restarts dwell on reentry into the band and retains the crossing time" {
  let runtime = Engine::new({ ..test_bundle(), schema_version: 3, })
  let events = []
  for
    i, observation in [
      (44.0, 0L),
      (52.0, 100_000L),
      (50.5, 210_000L),
      (53.0, 300_000L),
      (55.0, 400_000L),
      (57.0, 500_000L),
    ] {
    let (x, pts_us) = observation
    let result = runtime.apply({ ..test_frame(i + 1, x), pts_us, })
    events.push_iter(result.events.iter())
  }
  assert_eq(events.length(), 1)
  assert_true((events[0].pts_us - 75_000L).abs() <= 1L)
  assert_eq(events[0].confirmed_pts_us, 500_000L)
}

///|
test "v3 clears pending confirmation across gaps and missing tracks" {
  let config = { ..test_bundle(), schema_version: 3, }
  let source = Engine::new(config)
  let detector = Engine::new(config)
  for runtime in [source, detector] {
    ignore(runtime.apply(test_frame(1, 44.0)))
    assert_eq(runtime.apply(test_frame(2, 52.0)).events.length(), 0)
  }
  ignore(detector.apply({ ..test_frame(3, 54.0), detections: [], }))
  let source_frame = source.apply(test_frame(4, 56.0))
  assert_true(source_frame.gap is Some({ reason: "missing_frames", .. }))
  assert_eq(source_frame.events.length(), 0)
  let detector_frame = detector.apply(test_frame(4, 56.0))
  assert_true(detector_frame.gap is None)
  assert_eq(detector_frame.events.length(), 0)
  for runtime in [source, detector] {
    assert_eq(runtime.apply(test_frame(5, 58.0)).events.length(), 0)
    assert_eq(runtime.apply(test_frame(6, 59.0)).events.length(), 0)
  }
}

///|
test "v3 requires finite contact and recognizes the next valid reverse crossing" {
  let runtime = Engine::new({ ..test_bundle(), schema_version: 3, })
  let events = []
  for
    i, observation in [
      (44.0, 90.0),
      (50.0, 90.0),
      (54.0, 90.0),
      (55.0, 90.0),
      (56.0, 90.0),
      (56.0, 84.0),
      (55.0, 78.0),
      (53.0, 72.0),
      (50.0, 66.0),
      (47.0, 62.0),
      (45.0, 62.0),
      (43.0, 62.0),
    ] {
    let (x, bottom) = observation
    events.push_iter(runtime.apply(test_frame(i + 1, x, bottom~)).events.iter())
  }
  assert_eq(events.length(), 1)
  assert_eq(events[0].direction, "right_to_left")
  assert_eq(events[0].pts_us, 800_000L)
  assert_eq(events[0].confirmed_pts_us, 1_100_000L)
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
