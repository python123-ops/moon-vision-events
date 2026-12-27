///|
const WIDTH_BAND = 0.05

///|
const MIN_SAMPLES = 3

///|
const MIN_TRACKS = 3

///|
/// Each track contributes one median so a parked vehicle cannot dominate
/// the calibration. Sort only the private list of widths for this track.
fn track_median(values : Array[Double]) -> Double {
  values.sort()
  let n = values.length()
  (values[(n - 1) / 2] + values[n / 2]) / 2.0
}

///|
/// Propose a width filter for a fixed camera from its labelled vehicle
/// tracks. The default linear profile starts at the top of the image.
/// Only boxes near the finite horizontal line influence the fit. Validate
/// the returned rule on a separate recording before using it for counting.
pub fn fit_width(text : String) -> Json raise {
  let input = Sequence::parse(text)
  let width = input.width.to_double()
  let height = input.height.to_double()
  let (x0, y, x1) = (input.line[0], input.line[1], input.line[2])
  let tracks : Map[Int32, Array[Double]] = Map([])
  let mut clipped = 0
  for frame in input.frames {
    for target in frame.targets {
      let box = target.xyxy
      let center = (box[0] + box[2]) * 0.5 / width
      let bottom = box[3] / height
      // Keep boxes exactly on either boundary despite floating-point rounding.
      if center < x0 - 1.0e-12 ||
        center > x1 + 1.0e-12 ||
        (bottom - y).abs() > WIDTH_BAND + 1.0e-12 {
        continue
      }
      // The visible part of a box hitting an image edge is a lower bound.
      if box[0] <= 1.0 ||
        box[1] <= 1.0 ||
        box[2] >= width - 1.0 ||
        box[3] >= height - 1.0 {
        clipped += 1
        continue
      }
      let observations = tracks.get_or_init(target.track_id, () => [])
      observations.push((box[2] - box[0]) / width / bottom)
    }
  }
  let mut count = 0
  let mut samples = 0
  let mut narrowest : Double? = None
  for observations in tracks.values() {
    if observations.length() < MIN_SAMPLES {
      continue
    }
    samples += observations.length()
    count += 1
    let estimate = track_median(observations)
    narrowest = Some(estimate.min(narrowest.unwrap_or(estimate)))
  }
  let (reason, proposal) : (String, @engine.WidthFilter?) = match narrowest {
    Some(minimum) if count >= MIN_TRACKS => {
      // Allow one third for detector box variation and smaller vehicles.
      let floor = minimum * (2.0 / 3.0)
      if floor > 0.0 && floor <= 1.0 && y > 0.0 {
        (
          "ready_for_audit",
          Some({ min_width_at_bottom: floor, horizon_y: 0.0, }),
        )
      } else {
        ("invalid_projection", None)
      }
    }
    _ => ("insufficient_tracks", None)
  }
  let at_line = proposal.map(filter => filter.min_width_at_bottom * y * width)
  {
    "kind": "camera.width_fit",
    "schema_version": 1,
    "camera_id": input.camera_id,
    "session_id": input.session_id,
    "source_sha256": @engine.sha256_text(text),
    "line": input.line,
    "width": input.width,
    "height": input.height,
    "band_half_height": WIDTH_BAND,
    "minimum_samples": MIN_SAMPLES,
    "minimum_tracks": MIN_TRACKS,
    "eligible_tracks": count,
    "eligible_boxes": samples,
    "clipped_boxes": clipped,
    "short_tracks": tracks.length() - count,
    "narrowest_median": narrowest
    .map(v => Json::number(v))
    .unwrap_or(Json::null()),
    "min_width_at_line_px": at_line
    .map(v => Json::number(v))
    .unwrap_or(Json::null()),
    "reason": reason,
    "width_filter": proposal
    .map(filter => filter.to_json())
    .unwrap_or(Json::null()),
  }
}
