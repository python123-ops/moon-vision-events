///|
#derive(FromJson)
priv struct Label {
  track_id : Int32
  xyxy : Array[Double]
}

///|
#derive(FromJson)
priv struct Frame {
  frame_no : Int32
  targets : Array[Label]
}

///|
#derive(FromJson)
priv struct Sequence {
  camera_id : String
  session_id : String
  width : Int32
  height : Int32
  fps : Int32
  line : Array[Double]
  region : Array[Double]
  frames : Array[Frame]
}

///|
priv struct Anchor {
  index : Int32
  x : Double
  y : Double
  height : Double
  box : Array[Double]
}

///|
priv struct Contact {
  at : Double
  upward : Bool
  first : Anchor
  last : Anchor
  mut reversal : Bool
}

///|
fn Contact::direction(self : Contact) -> String {
  if self.upward {
    "left_to_right"
  } else {
    "right_to_left"
  }
}

///|
fn Contact::side_clipped(self : Contact, width : Double) -> Bool {
  self.first.box[0] <= 1.0 ||
  self.first.box[2] >= width - 1.0 ||
  self.last.box[0] <= 1.0 ||
  self.last.box[2] >= width - 1.0
}

///|
/// Preserve the reference generator's nearest-even rounding. Durations are
/// computed from zero-based source indices, never by adding rounded periods.
fn nearest(value : Double) -> Double {
  let base = value.to_int64()
  let rem = value - base.to_double()
  if rem > 0.5 || (rem == 0.5 && base % 2L == 1L) {
    (base + 1L).to_double()
  } else {
    base.to_double()
  }
}

///|
fn contact(
  previous : Anchor,
  current : Anchor,
  start : Double,
  line : Double,
  end : Double,
  period : Double,
) -> Contact? {
  let steps = current.index - previous.index
  if steps > 2 || (previous.y < line) == (current.y < line) {
    return None
  }
  let fraction = (line - previous.y) / (current.y - previous.y)
  let x = previous.x + fraction * (current.x - previous.x)
  if x < start || x > end {
    return None
  }
  Some({
    at: nearest(
      (previous.index.to_double() + fraction * steps.to_double()) * period,
    ),
    upward: previous.y > line,
    first: previous,
    last: current,
    reversal: false,
  })
}

///|
/// Scan successive contact intervals once. Report a possible label wobble
/// only when every intervening observation is close to the line. These flags
/// never modify the events used for scoring.
fn flag_returns(
  id : Int32,
  points : Array[Anchor],
  events : Array[Contact],
  period : Double,
  line : Double,
  height : Double,
  result : Array[Json],
) -> Int32 {
  let mut involved = 0
  let mut last_flagged = -1
  let mut cursor = 0
  for i = 1; i < events.length(); i = i + 1 {
    let a = events[i - 1]
    let b = events[i]
    if a.upward == b.upward || b.at - a.at > 1_000_000.0 {
      continue
    }
    while cursor < points.length() &&
          nearest(points[cursor].index.to_double() * period) < a.at {
      cursor += 1
    }
    let mut last = -1
    let mut maximum = 0.0
    let mut valid = true
    for j = cursor; j < points.length(); j = j + 1 {
      let point = points[j]
      if nearest(point.index.to_double() * period) > b.at {
        break
      }
      let distance = (point.y - line).abs()
      if (last >= 0 && point.index != last + 1) ||
        distance > (point.height / 8.0).max(0.01) {
        valid = false
        break
      }
      maximum = maximum.max(distance)
      last = point.index
    }
    if valid && last >= 0 {
      // Adjacent return pairs share a contact, even when times round alike.
      involved += if last_flagged == i - 1 { 1 } else { 2 }
      last_flagged = i
      a.reversal = true
      b.reversal = true
      result.push({
        "track_id": id,
        "first_us": a.at,
        "return_us": b.at,
        "max_distance_px": nearest(maximum * height * 1000.0) / 1000.0,
      })
    }
  }
  involved
}

///|
fn Sequence::parse(text : String) -> Sequence raise {
  let input : Sequence = @json.from_json(@wire.parse(text, 12))
  guard @engine.identifier(input.camera_id) &&
    @engine.identifier(input.session_id) &&
    input.width > 0 &&
    input.height > 0 &&
    input.fps > 0 &&
    input.fps <= 1000 &&
    input.frames.length() >= 2 else {
    raise @engine.Invalid("invalid annotation timeline")
  }
  guard input.line is [start, line, end] &&
    0.0 <= start &&
    start < end &&
    end <= 1.0 &&
    0.0 <= line &&
    line <= 1.0 &&
    input.region is [left, top, right, bottom] &&
    0.0 <= left &&
    left < right &&
    right <= 1.0 &&
    0.0 <= top &&
    top < bottom &&
    bottom <= 1.0 else {
    raise @engine.Invalid("invalid normalized line or region")
  }
  let width = input.width.to_double()
  let height = input.height.to_double()
  for index, frame in input.frames {
    guard frame.frame_no == index + 1 else {
      raise @engine.Invalid("expected source frame \{index + 1}")
    }
    let ids = Map([])
    for target in frame.targets {
      let id = target.track_id
      if ids.contains(id) {
        raise @engine.Invalid(
          "duplicate target \{id} at frame \{frame.frame_no}",
        )
      }
      guard id > 0 &&
        target.xyxy is [x0, y0, x1, y1] &&
        0.0 <= x0 &&
        x0 < x1 &&
        x1 <= width &&
        0.0 <= y0 &&
        y0 < y1 &&
        y1 <= height else {
        raise @engine.Invalid("invalid target at frame \{frame.frame_no}")
      }
      ids[id] = ()
    }
  }
  input
}

///|
fn Label::anchor(
  target : Label,
  index : Int32,
  width : Double,
  height : Double,
) -> Anchor {
  let x0 = target.xyxy[0]
  let y0 = target.xyxy[1]
  let x1 = target.xyxy[2]
  let y1 = target.xyxy[3]
  {
    index,
    x: (x0 + x1) / (2.0 * width),
    y: y1 / height,
    height: (y1 - y0) / height,
    box: target.xyxy,
  }
}

///|
/// Convert a single camera's consecutive, one-based source frames to
/// crossing references, half-open occupancy intervals and review flags.
/// The horizontal line [x0, y, x1] and rectangle [x0, y0, x1, y1] are
/// normalized. Each target has a positive track_id and a pixel xyxy box.
/// Empty frames must be supplied explicitly. Do not subsample the labels.
/// `occlusion_review` lists interrupted tracks for review, never extra counts.
pub fn annotate(text : String) -> Json raise {
  let input = Sequence::parse(text)
  let (start, line, end) = (input.line[0], input.line[1], input.line[2])
  let (left, top, right, bottom) = (
    input.region[0],
    input.region[1],
    input.region[2],
    input.region[3],
  )
  let period = 1_000_000.0 / input.fps.to_double()
  let width = input.width.to_double()
  let height = input.height.to_double()
  let previous : Map[Int32, Anchor] = Map([])
  let tracks : Map[Int32, Array[Anchor]] = Map([])
  let contacts : Map[Int32, Array[Contact]] = Map([])
  let truth : Array[Json] = []
  let occupancy : Array[Json] = []
  for index, frame in input.frames {
    let mut occupied = false
    for target in frame.targets {
      let id = target.track_id
      let point = target.anchor(index, width, height)
      let points = tracks.get_or_init(id, () => [])
      points.push(point)
      if left < point.x && point.x < right && top < point.y && point.y < bottom {
        occupied = true
      }
      // A point exactly on the line does not establish a side.
      if point.y == line {
        continue
      }
      let old = previous.get(id)
      previous[id] = point
      if old is Some(prior) &&
        contact(prior, point, start, line, end, period) is Some(hit) {
        contacts.get_or_init(id, () => []).push(hit)
        truth.push({
          "camera_id": input.camera_id,
          "session_id": input.session_id,
          "rule_id": 1,
          "direction": hit.direction(),
          "pts_us": hit.at,
        })
      }
    }
    if index + 1 < input.frames.length() {
      occupancy.push({
        "camera_id": input.camera_id,
        "session_id": input.session_id,
        "region_id": 1,
        "occupied": occupied,
        "start_us": nearest(index.to_double() * period),
        "end_us": nearest((index + 1).to_double() * period),
      })
    }
  }
  let flags = []
  for id, events in contacts {
    ignore(flag_returns(id, tracks[id], events, period, line, height, flags))
  }
  {
    "occupancy": occupancy,
    "crossings": truth,
    "near_line_reversals": flags,
    "occlusion_review": review_interruptions(
      input, tracks, start, line, end, period,
    ),
  }
}
