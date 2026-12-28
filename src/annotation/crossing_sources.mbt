///|
/// One reference event with the two source observations used to interpolate
/// it. Frame numbers are one-based in the supplied contiguous sequence.
pub struct CrossingSource {
  track_id : Int32
  pts_us : Int64
  direction : String
  first_frame : Int32
  last_frame : Int32
  near_line_reversal : Bool
  side_clipped : Bool
}

///|
pub struct SourceTimeline {
  camera_id : String
  session_id : String
  fps : Int32
  frame_count : Int32
  duration_us : Int64
  crossings : Array[CrossingSource]
}

///|
fn Sequence::tracks(input : Sequence) -> Map[Int32, Array[Anchor]] {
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
  tracks
}

///|
fn track_contacts(
  points : Array[Anchor],
  start : Double,
  y : Double,
  end : Double,
  period : Double,
) -> Array[Contact] {
  let mut previous : Anchor? = None
  let events = []
  for point in points {
    if point.y == y {
      continue
    }
    if previous is Some(a) &&
      contact(a, point, start, y, end, period) is Some(hit) {
      events.push(hit)
    }
    previous = Some(point)
  }
  events
}

///|
/// Attach source geometry to the same reference crossings used by annotate.
/// Times are relative to the first labelled frame. Return flags refer to
/// adjacent contacts on the same track, including distinct hits with tied PTS.
pub fn crossing_sources(text : String) -> SourceTimeline raise {
  let input = Sequence::parse(text)
  let (start, line, end) = (input.line[0], input.line[1], input.line[2])
  let period = 1_000_000.0 / input.fps.to_double()
  let width = input.width.to_double()
  let height = input.height.to_double()
  let crossings : Array[CrossingSource] = []
  for id, points in input.tracks() {
    let events = track_contacts(points, start, line, end, period)
    ignore(flag_returns(id, points, events, period, line, height, []))
    for hit in events {
      crossings.push({
        track_id: id,
        direction: hit.direction(),
        pts_us: hit.at.to_int64(),
        first_frame: hit.first.index + 1,
        last_frame: hit.last.index + 1,
        near_line_reversal: hit.reversal,
        side_clipped: hit.side_clipped(width),
      })
    }
  }
  {
    camera_id: input.camera_id,
    session_id: input.session_id,
    fps: input.fps,
    frame_count: input.frames.length(),
    duration_us: nearest((input.frames.length() - 1).to_double() * period).to_int64(),
    crossings,
  }
}
