///|
fn count_crossing() -> Unit raise {
  let model = @engine.sha256_text("synthetic-detector")
  let config : Json = {
    "schema_version": 10,
    "model_sha256": model,
    "minimum_score": 0.1,
    "stable_frames": 2,
    "max_gap_us": 700000,
    "window_us": 1000000,
    "cameras": [{
      "id": "gate",
      "lines": [{ "id": 1, "start": [0.5, 0.2], "end": [0.5, 0.8] }],
      "regions": [],
    }],
  }
  let gate = @engine.Engine::new(@engine.parse_bundle(config.stringify()))
  // The same 30 px box moves right across x = 64 between frames 3 and 4.
  let events = []
  for i, x in [44.0, 52.0, 60.0, 68.0, 76.0, 84.0, 92.0] {
    let result = gate.apply({
      schema_version: 1,
      camera_id: "gate",
      session_id: "demo",
      seq: i + 1,
      pts_us: i.to_int64() * 100_000L,
      width: 128,
      height: 100,
      model_sha256: model,
      detections: [
        { xyxy: [x - 15.0, 25.0, x + 15.0, 55.0], score: 0.9, class_id: 1, },
      ],
    })
    events.push_iter(result.events.iter())
  }
  guard events is [event] else { fail("expected one crossing") }
  assert_eq(event.kind, "line.crossed")
  assert_eq(event.direction, "left_to_right")
  assert_eq(event.pts_us, 250_000L)
  assert_eq(event.confirmed_pts_us, 400_000L)
  assert_eq(event.evidence_from_seq, 3)
  assert_eq(event.evidence_to_seq, 5)
  println(
    "\{event.kind} count=1 direction=\{event.direction} pts_us=\{event.pts_us} confirmed_us=\{event.confirmed_pts_us} evidence=\{event.evidence_from_seq}-\{event.evidence_to_seq}",
  )
}

///|
fn main {
  count_crossing() catch {
    error => {
      println("crossing check failed: \{error}")
      @env.exit(1)
    }
  }
}
