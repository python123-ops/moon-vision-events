///|
fn fitting_site() -> @engine.Bundle raise {
  let camera : Json = {
    "id": "gate",
    "lines": [{ "id": 1, "start": [0.9, 0.5], "end": [0.1, 0.5] }],
    "regions": [],
  }
  let config : Json = {
    "schema_version": 12,
    "model_sha256": @engine.sha256_text("detector"),
    "minimum_score": 0.1,
    "stable_frames": 2,
    "max_gap_us": 700000,
    "window_us": 1000000,
    "cameras": [
      camera,
      {
        "id": "other",
        "lines": [{ "id": 2, "start": [0.0, 0.2], "end": [1.0, 0.2] }],
        "regions": [],
      },
    ],
  }
  @engine.parse_bundle(config.stringify())
}

///|
test "candidate targets one camera and preserves the directed line" {
  let base = fitting_site()
  let proposal : Json = {
    "kind": "camera.width_fit",
    "reason": "ready_for_audit",
    "camera_id": "gate",
    "line": [0.1, 0.5, 0.9],
    "width_filter": { "min_width_at_bottom": 0.25, "horizon_y": 0 },
  }
  let earlier = base.id()
  let changed = width_candidate(base, proposal)
  assert_eq(changed.schema_version, 13)
  assert_eq(base.id(), earlier)
  assert_true(base.id() != changed.id())
  assert_eq(changed.cameras[0].lines[0].start, [0.9, 0.5])
  assert_eq(changed.cameras[1].to_json(), base.cameras[1].to_json())
  assert_eq(camera_width(base, "gate"), Json::null())
  assert_true(
    camera_width(changed, "gate") is { "min_width_at_bottom": 0.25, .. },
  )
  assert_eq(width_candidate(changed, proposal).id(), changed.id())
  let latest = { ..base, schema_version: 14, }
  assert_eq(width_candidate(latest, proposal).schema_version, 14)
  for id in ["unknown", "other"] {
    guard proposal is Object(fields) else { fail("fixture") }
    fields["camera_id"] = Json::string(id)
    try width_candidate(base, proposal) catch {
      @engine.Invalid(_) => ()
      err => raise err
    } noraise {
      _ => fail("wrong camera or line cannot accept the fit")
    }
  }
}
