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
fn LineRule::observe(
  self : LineRule,
  frame : DetectionFrame,
  box : @mbmot.BoundingBox,
  last : LineEvidence?,
) -> LineEvidence {
  let x = (box.x1() + box.x2()) * 0.5 / frame.width.to_double()
  let y = box.y2() / frame.height.to_double()
  let dx = self.end[0] - self.start[0]
  let dy = self.end[1] - self.start[1]
  let side = dx * (y - self.start[1]) - dy * (x - self.start[0])
  let current = { seq: frame.seq, pts_us: frame.pts_us, x, y, side, }
  let previous = match last {
    Some(entry) if entry.observed_seq + 1 == frame.seq => entry
    _ => { observed_seq: frame.seq, anchor: None, pending: None, }
  }
  if side.abs() < 0.000000000001 {
    return {
      observed_seq: frame.seq,
      anchor: previous.anchor,
      pending: previous.pending,
    }
  }
  let pending = match previous.anchor {
    Some(start) if (start.side > 0.0) != (side > 0.0) => {
      let fraction = start.side / (start.side - side)
      let ix = start.x + fraction * (x - start.x) - self.start[0]
      let iy = start.y + fraction * (y - start.y) - self.start[1]
      let projection = ix * dx + iy * dy
      if -0.000000000001 <= projection &&
        projection <= dx * dx + dy * dy + 0.000000000001 {
        Some({
          before_seq: start.seq,
          after_seq: frame.seq,
          pts_us: start.pts_us +
          (fraction * (frame.pts_us - start.pts_us).to_double()).to_int64(),
          direction: if start.side > 0.0 {
            "left_to_right"
          } else {
            "right_to_left"
          },
        })
      } else {
        None
      }
    }
    _ => previous.pending
  }
  { observed_seq: frame.seq, anchor: Some(current), pending, }
}
