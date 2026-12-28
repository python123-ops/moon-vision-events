///|
/// Separate accumulators keep a bad region from being hidden by a larger one.
pub struct RegionAudit {
  camera_id : String
  session_id : String
  start_us : Int64
  end_us : Int64
  regions : Map[Int32, OccupancyEvaluator]
}

///|
/// A deployment check uses a single media clock and a contiguous common
/// labelling interval. General score reports can still use sparse labels.
pub fn RegionAudit::parse(
  text : String,
  bundle : @engine.Bundle,
) -> RegionAudit raise {
  let all = OccupancyEvaluator::parse(text, bundle)
  let regions = Map([])
  let mut scope = None
  for key, track in all.tracks {
    let (camera, session, region) = key
    let start = track.labels[0].start_us
    let mut end = start
    for label in track.labels {
      guard label.start_us == end else {
        raise @engine.Invalid("audit requires continuous occupancy labels")
      }
      end = label.end_us
    }
    let current = (camera, session, start, end)
    if scope is Some(first) && first != current {
      raise @engine.Invalid(
        "audit requires one camera, session and time interval",
      )
    }
    scope = Some(current)
    regions[region] = {
      ..all,
      tracks: Map([
        (key, { ..track, coverage: Some(CoverageLog::new(start, end)), }),
      ]),
      labelled_us: end - start,
      errors: { positive: [], negative: [], },
    }
  }
  guard scope is Some((camera_id, session_id, start_us, end_us)) else {
    raise @engine.Invalid("missing audit labels")
  }
  guard bundle.cameras
    .iter()
    .any(camera => {
      camera.id == camera_id && camera.regions.length() == regions.length()
    }) else {
    raise @engine.Invalid("every region on the audited camera must have labels")
  }
  { camera_id, session_id, start_us, end_us, regions, }
}
