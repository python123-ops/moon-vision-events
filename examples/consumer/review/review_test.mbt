///|
/// A stopped car counts inside this queue. The rectangle masks an adjacent
/// parking place by box centre and does not alter the counting line.
fn gate() -> @engine.Engine raise {
  let queue : @engine.QueueRule = {
    hold_ms: 200,
    exclude_centers_xyxy: [[0.6, 0.3, 0.75, 0.5]],
  }
  let config : Json = {
    "schema_version": 12,
    "model_sha256": @engine.sha256_text("synthetic-detector"),
    "minimum_score": 0.1,
    "stable_frames": 2,
    "max_gap_us": 700000,
    "window_us": 1000000,
    "cameras": [
      {
        "id": "gate",
        "lines": [{ "id": 1, "start": [0.5, 0.2], "end": [0.5, 0.8] }],
        "regions": [
          {
            "id": 1,
            "vertices": [[0.2, 0.2], [0.8, 0.2], [0.8, 0.9], [0.2, 0.9]],
            "queue": queue,
          },
        ],
      },
    ],
  }
  @engine.Engine::new(@engine.parse_bundle(config.stringify()))
}

///|
fn observe(
  gate : @engine.Engine,
  seq : Int32,
  x : Double?,
) -> @engine.FrameResult raise {
  gate.apply({
    schema_version: 1,
    camera_id: "gate",
    session_id: "example",
    model_sha256: gate.bundle.model_sha256,
    seq,
    pts_us: (seq - 1).to_int64() * 80_000L,
    width: 100,
    height: 100,
    detections: match x {
      Some(x) =>
        [{ xyxy: [x - 15.0, 25.0, x + 15.0, 55.0], score: 0.9, class_id: 1, }]
      None => []
    },
  })
}

///|
test "line review keeps the original reference and counts a shared return once" {
  let tracks : Json = {
    "camera_id": "gate",
    "session_id": "queue",
    "width": 100,
    "height": 100,
    "fps": 25,
    "line": [0.1, 0.5, 0.9],
    "region": [0.1, 0.5, 0.9, 0.9],
    "frames": [49, 51, 49, 51].mapi((i, bottom) => {
      let frame : Json = {
        "frame_no": i + 1,
        "targets": [{ "track_id": 1, "xyxy": [40, 25, 60, bottom] }],
      }
      frame
    }),
  }
  let timeline = @annotation.crossing_sources(tracks.stringify())
  assert_eq(timeline.duration_us, 120_000L)
  assert_eq(timeline.crossings.length(), 3)
  for i, hit in timeline.crossings {
    assert_eq(hit.track_id, 1)
    assert_eq(hit.first_frame, i + 1)
    assert_eq(hit.last_frame, i + 2)
    assert_true(hit.near_line_reversal)
  }
  assert_true(
    @annotation.review_line(tracks.stringify())
    is { "candidates": [{ "crossings": 3, "reversal_crossings": 3, .. }, ..], .. },
  )
}

///|
fn queued_departure(
  version : Int32,
  moderate~ : Bool = false,
) -> @engine.VisionEvent raise {
  let base = gate().bundle
  let line : @engine.LineRule = { id: 1, start: [0.2, 0.5], end: [0.8, 0.5], }
  let camera = { ..base.cameras[0], lines: [line], }
  let config = { ..base, schema_version: version, cameras: [camera], }
  let engine = @engine.Engine::new(@engine.parse_bundle(config.to_json().stringify()))
  let events = []
  for i in 0..<=41 {
    let y = 50.5 + (i - 30).max(-6).to_double()
    let result = engine.apply({
      schema_version: 1,
      camera_id: "gate",
      session_id: "departure",
      model_sha256: config.model_sha256,
      seq: i + 1,
      pts_us: i.to_int64() * 80_000L,
      width: 100,
      height: 100,
      detections: [
        {
          xyxy: [35.0, y - 30.0, 65.0, y],
          score: if i < 35 || (moderate && i == 35) { 0.4 } else { 0.9 },
          class_id: 1,
        },
      ],
    })
    events.append(result.events)
  }
  assert_eq(events.length(), 1)
  events[0]
}

///|
test "schema 17 confirms a queued car upon sustained departure" {
  assert_eq(queued_departure(17).confirmed_pts_us, 3_040_000L)
}

///|
test "schema 18 can reduce confirmation delay without moving the crossing" {
  let a = queued_departure(17, moderate=true)
  let b = queued_departure(18, moderate=true)
  assert_eq(a.pts_us, b.pts_us)
  assert_eq(a.confirmed_pts_us - b.confirmed_pts_us, 80_000L)
  let delays = [a.confirmed_pts_us - a.pts_us, b.confirmed_pts_us - b.pts_us]
  let summary = @report.confirmation_delay_summary(delays)
  assert_true(summary is { "samples": 2, .. })
  assert_true(delays[0] > delays[1])
}

///|
test "camera width policy counts rejected detections and preserves elapsed time" {
  let base = gate().bundle
  let rule : @engine.WidthFilter = { min_width_at_bottom: 0.6, horizon_y: 0.0 }
  let camera = { ..base.cameras[0], width_filter: Some(rule), }
  let bundle = { ..base, schema_version: 13, cameras: [camera], }
  let updated = @engine.Engine::new(@engine.parse_bundle(bundle.to_json().stringify()))
  assert_eq(observe(updated, 1, Some(40.0)).width_rejected, 1)
  let next = observe(updated, 2, None)
  assert_eq(next.width_rejected, 0)
  assert_eq(next.occupancy[0].observed_us, 80_000L)
  assert_eq(next.occupancy[0].occupied_us, 0L)
}

///|
test "only a car in the queue extends occupancy across a brief missed detection" {
  for position in [40.0, 65.0] {
    let camera = gate()
    for seq in 1..<=6 {
      ignore(observe(camera, seq, Some(position)))
    }
    ignore(observe(camera, 7, None))
    // Frame 8 closes the 80 ms interval from 480 ms to 560 ms.
    let held = observe(camera, 8, None).occupancy[0]
    assert_eq(held.observed_us, 80_000L)
    assert_eq(held.occupied_us, if position == 40.0 { 80_000L } else { 0L })
    assert_eq(observe(camera, 9, None).occupancy[0].occupied_us, 0L)
  }
}

///|
test "review a slow departure without changing the crossing score" {
  let camera = gate()
  let positions = Array::make(14, 45.0)
  positions.push_iter(
    [
      46.0, 47.0, 48.0, 49.0, 51.0, 52.0, 53.0, 54.0, 55.0, 56.0, 57.0, 58.0, 59.0,
    ].iter(),
  )
  let events = []
  for i, x in positions {
    events.push_iter(observe(camera, i + 1, Some(x)).events.iter())
  }
  guard events is [event] else { fail("expected one slow departure") }
  let prediction = @evaluation.of_event(event)
  assert_eq(prediction.pts_us, 1_400_000L)
  assert_eq(event.confirmed_pts_us, 1_840_000L)
  // A label 600 ms later falls outside the 500 ms matching tolerance.
  let reference = { ..prediction, pts_us: 2_000_000L, }
  let result = @evaluation.evaluate([reference], [prediction])
  let hints = @evaluation.timing_review(result)
  guard hints is [hint] else { fail("expected one timing hint") }
  assert_eq(hint.offset_us, -600_000L)
  assert_eq(result.missing[hint.missing_index].pts_us, reference.pts_us)
  assert_eq(result.added[hint.added_index].pts_us, prediction.pts_us)
  assert_eq(result.score.fp, 1)
  assert_eq(result.score.fn_count, 1)
}

///|
test "a source frame can close an interval missed by fixed-rate sampling" {
  let bundle = { ..gate().bundle, schema_version: 16 }
  let labels =
    #|[{"camera_id":"gate","session_id":"example","region_id":1,"start_us":0,"end_us":120000,"occupied":false}]
  let audit = @evaluation.RegionAudit::parse(labels, bundle)
  let engine = @engine.Engine::new(bundle)
  for index, time in [0L, 80_000L, 120_000L] {
    let frame : @engine.DetectionFrame = {
      schema_version: 1, camera_id: "gate", session_id: "example",
      seq: index + 1, pts_us: time, model_sha256: bundle.model_sha256,
      width: 100, height: 100, detections: [],
    }
    for interval in engine.apply(frame).occupancy {
      audit.regions[interval.region_id].observe(interval, frame.pts_us)
    }
    let region = audit.coverage()[0]
    if index == 1 {
      assert_eq(region.unobserved_us, 40_000L)
      assert_eq(region.longest_gaps[0].position, "trailing")
    }
    if index == 2 {
      assert_eq(region.observed_us, 120_000L)
      assert_eq(region.gap_count, 0)
    }
  }
}
