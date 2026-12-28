///|
priv struct Anchor {
  seq : Int32
  pts_us : Int64
  x : Double
  y : Double
  side : Double
}

///|
priv struct Crossing {
  raw_contact_us : Int64?
  before_seq : Int32
  after_seq : Int32
  pts_us : Int64
  direction : String
}

///|
priv struct LineEvidence {
  observed_seq : Int32
  anchor : Anchor?
  pending : Crossing?
}

///|
fn DetectionFrame::bottom_center(
  self : DetectionFrame,
  box : @mbmot.BoundingBox,
) -> (Double, Double) {
  (
    (box.x1() + box.x2()) * 0.5 / self.width.to_double(),
    box.y2() / self.height.to_double(),
  )
}

///|
fn LineRule::anchor(
  self : LineRule,
  frame : DetectionFrame,
  box : @mbmot.BoundingBox,
) -> Anchor {
  let (x, y) = frame.bottom_center(box)
  let dx = self.end[0] - self.start[0]
  let dy = self.end[1] - self.start[1]
  let side = dx * (y - self.start[1]) - dy * (x - self.start[0])
  { seq: frame.seq, pts_us: frame.pts_us, x, y, side, }
}

///|
fn Anchor::on_line(self : Anchor) -> Bool {
  self.side.abs() < 0.000000000001
}

///|
fn Anchor::direction(self : Anchor) -> String {
  if self.side > 0.0 {
    "left_to_right"
  } else {
    "right_to_left"
  }
}

///|
fn Anchor::interpolate_time(
  self : Anchor,
  next : Anchor,
  fraction : Double,
) -> Int64 {
  self.pts_us + (fraction * (next.pts_us - self.pts_us).to_double()).to_int64()
}

///|
fn LineRule::intersection(
  self : LineRule,
  before : Anchor,
  after : Anchor,
) -> Crossing? {
  let dx = self.end[0] - self.start[0]
  let dy = self.end[1] - self.start[1]
  let fraction = before.side / (before.side - after.side)
  let ix = before.x + fraction * (after.x - before.x) - self.start[0]
  let iy = before.y + fraction * (after.y - before.y) - self.start[1]
  let projection = ix * dx + iy * dy
  guard -0.000000000001 <= projection &&
    projection <= dx * dx + dy * dy + 0.000000000001 else {
    return None
  }
  Some({
    before_seq: before.seq,
    raw_contact_us: None,
    after_seq: after.seq,
    pts_us: before.interpolate_time(after, fraction),
    direction: before.direction(),
  })
}

///|
fn LineRule::observe(
  self : LineRule,
  frame : DetectionFrame,
  box : @mbmot.BoundingBox,
  last : LineEvidence?,
) -> LineEvidence {
  let current = self.anchor(frame, box)
  let previous = match last {
    Some(entry) if entry.observed_seq + 1 == frame.seq => entry
    _ => { observed_seq: frame.seq, anchor: None, pending: None, }
  }
  if current.on_line() {
    return {
      observed_seq: frame.seq,
      anchor: previous.anchor,
      pending: previous.pending,
    }
  }
  let pending = match previous.anchor {
    Some(start) if (start.side > 0.0) != (current.side > 0.0) =>
      self.intersection(start, current)
    _ => previous.pending
  }
  { observed_seq: frame.seq, anchor: Some(current), pending, }
}

///|
priv struct FiniteLineState {
  latest : Anchor
  origin : Anchor?
  contact_us : Int64?
  destination_samples : Int32
  pending : Crossing?
}

///|
fn FiniteLineState::start(point : Anchor) -> FiniteLineState {
  {
    latest: point,
    origin: if point.on_line() {
      None
    } else {
      Some(point)
    },
    contact_us: None,
    destination_samples: 0,
    pending: None,
  }
}

///|
fn LineRule::contact(
  self : LineRule,
  previous : Anchor,
  point : Anchor,
) -> Int64? {
  let dx = self.end[0] - self.start[0]
  let dy = self.end[1] - self.start[1]
  let end = dx * dx + dy * dy
  let eps = 0.000000000001
  let to = (point.x - self.start[0]) * dx + (point.y - self.start[1]) * dy
  if !previous.on_line() {
    if -eps <= to && to <= end + eps {
      return Some(point.pts_us)
    }
    return None
  }
  // The track can move along the line and reach the segment between samples.
  let from = (previous.x - self.start[0]) * dx +
    (previous.y - self.start[1]) * dy
  if from < -eps && to >= 0.0 {
    Some(previous.interpolate_time(point, -from / (to - from)))
  } else if from > end + eps && to <= end {
    Some(previous.interpolate_time(point, (end - from) / (to - from)))
  } else if -eps <= from && from <= end + eps {
    Some(previous.pts_us)
  } else {
    None
  }
}

///|
fn LineRule::advance(
  self : LineRule,
  point : Anchor,
  last : FiniteLineState?,
  stable_frames : Int32,
) -> (FiniteLineState, Crossing?) {
  guard last is Some(previous) && previous.latest.seq + 1 == point.seq else {
    return (FiniteLineState::start(point), None)
  }
  if point.on_line() {
    let contact_us = match previous.contact_us {
      Some(_) => previous.contact_us
      None => self.contact(previous.latest, point)
    }
    return ({ ..previous, latest: point, contact_us, }, None)
  }
  guard previous.origin is Some(before) &&
    (before.side > 0.0) != (point.side > 0.0) else {
    // A return to the origin cancels the unconfirmed crossing.
    return (FiniteLineState::start(point), None)
  }
  let pending = if previous.destination_samples > 0 {
    previous.pending
  } else if previous.latest.on_line() {
    previous.contact_us.map(pts_us => {
      before_seq: before.seq,
      raw_contact_us: None,
      after_seq: point.seq,
      pts_us,
      direction: before.direction(),
    })
  } else {
    self.intersection(before, point)
  }
  let destination_samples = previous.destination_samples + 1
  if destination_samples >= stable_frames {
    return (FiniteLineState::start(point), pending)
  }
  (
    {
      latest: point,
      origin: previous.origin,
      contact_us: None,
      destination_samples,
      pending,
    },
    None,
  )
}
