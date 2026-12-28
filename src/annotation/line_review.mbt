///|
/// Distance to the closer endpoint, measured against the box width interpolated
/// at the same instant as the segment intersection. Only called for a hit.
fn near_endpoint(
  a : Anchor,
  b : Anchor,
  start : Double,
  y : Double,
  end : Double,
  width : Double,
) -> Bool {
  let f = (y - a.y) / (b.y - a.y)
  let x = a.x + f * (b.x - a.x)
  let first = a.box[2] - a.box[0]
  let last = b.box[2] - b.box[0]
  let span = (first + f * (last - first)) / width
  (x - start).min(end - x) <= span / 8.0 + 1.0e-12
}

///|
fn Sequence::review_position(
  self : Sequence,
  tracks : Map[Int32, Array[Anchor]],
  y : Double,
  offset : Double,
) -> Json {
  let (start, end) = (self.line[0], self.line[2])
  let period = 1_000_000.0 / self.fps.to_double()
  let width = self.width.to_double()
  let height = self.height.to_double()
  let mut crossings = 0
  let mut distinct = 0
  let mut pairs = 0
  let mut involved = 0
  let mut clipped = 0
  let mut endpoints = 0
  for id, points in tracks {
    let mut previous : Anchor? = None
    let events = []
    for point in points {
      if point.y == y {
        continue
      }
      if previous is Some(a) &&
        contact(a, point, start, y, end, period) is Some(hit) {
        events.push(hit)
        if a.box[0] <= 1.0 ||
          a.box[2] >= width - 1.0 ||
          point.box[0] <= 1.0 ||
          point.box[2] >= width - 1.0 {
          clipped += 1
        }
        if near_endpoint(a, point, start, y, end, width) {
          endpoints += 1
        }
      }
      previous = Some(point)
    }
    if events.is_empty() {
      continue
    }
    distinct += 1
    crossings += events.length()
    if events.length() >= 2 {
      let flags = []
      involved += flag_returns(id, points, events, period, y, height, flags)
      pairs += flags.length()
    }
  }
  {
    "offset_y": offset,
    "y": y,
    "crossings": crossings,
    "distinct_tracks": distinct,
    "near_line_reversals": pairs,
    "reversal_crossings": involved,
    "side_clipped_crossings": clipped,
    "near_endpoint_crossings": endpoints,
  }
}

///|
/// Review labelled crossings on the original horizontal segment and in-frame
/// parallels at ±1% and ±2% of image height. Positive offsets move down.
/// Side clipping means either bracketing box is within one pixel of a side.
/// A near-endpoint crossing is within one eighth of the interpolated box width.
/// Flags can overlap. The report never changes the references or ranks lines.
pub fn review_line(text : String) -> Json raise {
  let input = Sequence::parse(text)
  let width = input.width.to_double()
  let height = input.height.to_double()
  let tracks : Map[Int32, Array[Anchor]] = Map([])
  for index, frame in input.frames {
    for target in frame.targets {
      tracks
      .get_or_init(target.track_id, () => [])
      .push(target.anchor(index, width, height))
    }
  }
  let origin = input.line[1]
  let percent = nearest(origin * 100.0)
  let candidates = []
  for shift in [0, -1, 1, -2, 2] {
    let offset = shift.to_double() / 100.0
    // Preserve exact contact at a whole-percent line (e.g. 0.29 − 0.01).
    let y = if percent / 100.0 == origin {
      (percent + shift.to_double()) / 100.0
    } else {
      origin + offset
    }
    if y >= 0.0 && y <= 1.0 {
      candidates.push(input.review_position(tracks, y, offset))
    }
  }
  {
    "kind": "annotation.line_review",
    "schema_version": 1,
    "camera_id": input.camera_id,
    "session_id": input.session_id,
    "source_sha256": @engine.sha256_text(text),
    "width": input.width,
    "height": input.height,
    "fps": input.fps,
    "line": input.line,
    "original_y": origin,
    "candidates": candidates,
  }
}
