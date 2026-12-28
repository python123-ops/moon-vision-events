///|
fn miss_source(hit : @annotation.CrossingSource) -> Json {
  {
    "track_id": hit.track_id,
    "first_frame": hit.first_frame,
    "last_frame": hit.last_frame,
    "near_line_reversal": hit.near_line_reversal,
    "side_clipped": hit.side_clipped,
  }
}

///|
/// Explain candidate misses using the original one-based source frames.
/// The audit clock is absolute, while source frame 1 starts at time zero.
/// Reference identity is checked with multiplicity before attribution.
pub fn review_misses(
  annotation_text : String,
  audit_text : String,
) -> Json raise {
  let source = @wire.parse(audit_text, 20)
  let audit : Audit = @json.from_json(source)
  ignore(audit.validate(source))
  let area = audit.occupancy
  let labels = @annotation.crossing_sources(annotation_text)
  guard area.camera_id == labels.camera_id &&
    area.session_id == labels.session_id &&
    area.end_us - area.start_us == labels.duration_us else {
    raise @engine.Invalid(
      "annotation camera, session or duration differs from audit",
    )
  }
  let hits : Map[(Int64, String), Array[@annotation.CrossingSource]] = Map([])
  for hit in labels.crossings {
    let key = (area.start_us + hit.pts_us, hit.direction)
    hits.get_or_init(key, () => []).push(hit)
  }
  let candidate = audit.candidate
  let references = candidate.matched.map(pair => pair.reference) +
    candidate.missing
  let expected : Map[(Int64, String), Int32] = Map([])
  guard references.length() == labels.crossings.length() &&
    audit.baseline.added.iter().all(e => e.rule_id == 1) &&
    candidate.added.iter().all(e => e.rule_id == 1) else {
    raise @engine.Invalid("expected the same references on counting line 1")
  }
  for event in references {
    let key = (event.pts_us, event.direction)
    let count = expected.get_or_default(key, 0) + 1
    guard event.rule_id == 1 &&
      hits.get(key) is Some(group) &&
      count <= group.length() else {
      raise @engine.Invalid("annotation crossing differs from audit")
    }
    expected[key] = count
  }
  let misses : Map[(Int64, String), Int32] = Map([])
  for event in candidate.missing {
    let key = (event.pts_us, event.direction)
    misses[key] = misses.get_or_default(key, 0) + 1
  }
  let tracks : Map[Int32, Array[Json]] = Map([])
  let ambiguous : Array[Json] = []
  let mut ambiguous_count = 0
  let keys = misses.keys().to_array()
  keys.sort()
  for key in keys {
    let (pts_us, direction) = key
    let group = hits[key]
    let missing_count = misses[key]
    if missing_count < group.length() {
      // A matched reference carries no track ID. Any subset of these
      // simultaneous crossings could account for the missing events.
      ambiguous_count += missing_count
      group.sort_by((a, b) => {
        (a.track_id, a.first_frame).compare((b.track_id, b.first_frame))
      })
      ambiguous.push({
        "pts_us": pts_us,
        "direction": direction,
        "missing_count": missing_count,
        "candidates": group.map(miss_source),
      })
    }
  }
  // Iterate in source order to keep opposite directions at a rounded tie
  // in the order of the observations that bracket them.
  for hit in labels.crossings {
    let pts_us = area.start_us + hit.pts_us
    let key = (pts_us, hit.direction)
    if misses.get_or_default(key, 0) == hits[key].length() {
      tracks
      .get_or_init(hit.track_id, () => [])
      .push({
        "pts_us": pts_us,
        "direction": hit.direction,
        "first_frame": hit.first_frame,
        "last_frame": hit.last_frame,
        "near_line_reversal": hit.near_line_reversal,
        "side_clipped": hit.side_clipped,
      })
    }
  }
  let ids = tracks.keys().to_array()
  ids.sort()
  let grouped : Array[Json] = ids.map(id => {
    "track_id": id,
    "events": tracks[id],
  })
  {
    "kind": "camera.misses",
    "schema_version": 1,
    "camera_id": area.camera_id,
    "session_id": area.session_id,
    "start_us": area.start_us,
    "end_us": area.end_us,
    "recording_fingerprint": area.recording_fingerprint,
    "candidate_bundle_id": audit.candidate_bundle_id,
    "source_sha256": @engine.sha256_text(annotation_text),
    "fps": labels.fps,
    "frame_count": labels.frame_count,
    "reference_count": references.length(),
    "missing_count": candidate.missing.length(),
    "ambiguous_count": ambiguous_count,
    "tracks": grouped,
    "ambiguous": ambiguous,
  }
}
