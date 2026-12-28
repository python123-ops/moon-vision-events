///|
/// A partially occluded approach can start with two weak boxes. The
/// second must be stronger, and a third, strong observation must still
/// pass the heading check before this pair can supply crossing evidence.
fn Passage::weak_pair(
  self : Passage,
  next : PassageSample,
  cost : Double,
) -> Bool {
  self.latest.score >= 0.15 &&
  next.score > self.latest.score &&
  next.score < 0.25 &&
  !self.latest.clipped &&
  !next.clipped &&
  cost < 0.0625 &&
  self.latest.distance2(next) >= 0.01 &&
  self.lines.iter().any(state => state.origin is Some(_))
}

///|
/// A horizontal line ending within an occupied lane is sensitive to
/// subpixel error. Reject oblique entries supported only by the endpoint
/// and uncertain departures that are already leaving the segment.
fn LineRule::ambiguous_end(
  self : LineRule,
  frame : DetectionFrame,
  start : PassageSample,
  track : Passage,
  sample : PassageSample,
  hit : Crossing,
  version : Int32,
) -> Bool {
  let a = track.latest
  guard self.start[1] == self.end[1] &&
    a.seq == hit.before_seq &&
    sample.pts_us - a.pts_us <= DENSE_STEP_US else {
    return false
  }
  let y = self.start[1]
  let bottom = a.cy + a.h * 0.5
  let fraction = (y - bottom) / (sample.cy + sample.h * 0.5 - bottom)
  let x = a.cx + fraction * (sample.cx - a.cx)
  let lo = self.start[0].min(self.end[0])
  let hi = self.start[0].max(self.end[0])
  let left = x - lo <= hi - x
  fn inside(cx : Double) -> Double {
    if left {
      cx - lo
    } else {
      hi - cx
    }
  }
  let margin = inside(x)
  // A weak detection entering from a side can more than double in
  // visible width before it reaches the endpoint. Its centre may enter
  // the segment mainly because the rest of the box becomes visible.
  if version >= 18 &&
    start.score < 0.5 &&
    track.previous is Some(prior) &&
    prior.seq + 1 == a.seq &&
    a.seq + 1 == sample.seq &&
    prior.score < 0.5 &&
    a.score < 0.5 &&
    sample.score < 0.75 &&
    inside(start.cx) < 0.0 &&
    inside(sample.cx) > inside(a.cx) &&
    margin <= a.w &&
    a.w >= 2.0 * start.w &&
    (start.cy + start.h * 0.5 - y).abs() <= a.h * 0.5 &&
    (if left {
      start.box.x1() <= 1.0
    } else {
      start.box.x2() >= frame.width.to_double() - 1.0
    }) {
    return true
  }
  if margin > a.w / 8.0 {
    return false
  }
  if inside(sample.cx) < inside(a.cx) {
    return a.score < 0.5
  }
  if inside(start.cx) >= 0.0 {
    return false
  }
  if inside(a.cx) < 0.0 {
    return margin * frame.width.to_double() < 0.5
  }
  // Slow drift from outside the segment, without a clear approach
  // inside the segment during either of the last two steps.
  guard track.previous is Some(p) &&
    a.pts_us - p.pts_us <= DENSE_STEP_US &&
    inside(p.cx) >= 0.0 &&
    inside(p.cx) < inside(a.cx) &&
    inside(a.cx) < inside(sample.cx) else {
    return false
  }
  margin <= a.w / 16.0 &&
  inside(sample.cx) - inside(p.cx) < a.w / 32.0 &&
  (bottom - y).abs() < a.h / 8.0 &&
  (p.cy + p.h * 0.5 - y).abs() < p.h / 8.0
}

///|
/// At a lateral exit the visible width keeps shrinking. Two strong
/// samples beyond the line can corroborate the crossing before the
/// vehicle disappears. Never infer an unobserved intersection.
fn LineRule::cropped_exit(
  self : LineRule,
  frame : DetectionFrame,
  start : PassageSample,
  track : Passage,
  sample : PassageSample,
  hit : Crossing,
) -> Bool {
  let b = track.latest
  guard self.start[1] == self.end[1] &&
    track.previous is Some(a) &&
    a.seq == hit.before_seq &&
    sample.pts_us - b.pts_us <= DENSE_STEP_US &&
    b.pts_us - a.pts_us <= DENSE_STEP_US else {
    return false
  }
  self.crop_clearance(frame, start, a, b, sample)
}

///|
/// The same geometry applies to a two-step exit and a longer observed
/// exit at a higher frame rate. The last two boxes must both be beyond.
fn LineRule::crop_clearance(
  self : LineRule,
  frame : DetectionFrame,
  start : PassageSample,
  a : PassageSample,
  b : PassageSample,
  sample : PassageSample,
) -> Bool {
  guard a.score >= 0.5 &&
    b.score >= 0.5 &&
    sample.score >= 0.5 &&
    start.score >= 0.25 &&
    b.w < a.w &&
    sample.w < b.w &&
    sample.w <= 0.875 * a.w &&
    a.visible_height(frame) &&
    b.visible_height(frame) &&
    sample.visible_height(frame) else {
    return false
  }
  let left = b.box.x1() <= 1.0 &&
    sample.box.x1() <= 1.0 &&
    sample.cx < b.cx &&
    b.cx < a.cx
  let right = frame.width.to_double() - 1.0
  let rightward = b.box.x2() >= right &&
    sample.box.x2() >= right &&
    sample.cx > b.cx &&
    b.cx > a.cx
  let y = self.start[1]
  let sign = if sample.cy + 0.5 * sample.h > y { 1.0 } else { -1.0 }
  fn top(s : PassageSample) -> Double {
    sign * (s.cy - 0.5 * s.h)
  }
  fn beyond(s : PassageSample) -> Bool {
    sign * (s.cy + 0.5 * s.h - y) >= s.h / 32.0
  }
  (left || rightward) &&
  beyond(b) &&
  beyond(sample) &&
  top(b) > top(a) &&
  top(sample) > top(b) &&
  top(sample) - top(a) >= (sample.h + a.h) / 16.0 &&
  sign * (sample.cy - start.cy) >= (sample.h + start.h) / 8.0
}

///|
priv struct ConfirmedPassage {
  id : Int32
  hit : Crossing
  sample : PassageSample
}

///|
/// Partial and full detections of the same vehicle may form two paths.
/// Compare only overlapping evidence on the same line and in the same
/// segment. The cache spans at most three frames, regardless of frame rate.
fn ConfirmedPassage::overlaps(
  self : ConfirmedPassage,
  id : Int32,
  hit : Crossing,
  sample : PassageSample,
) -> Bool {
  let prior = self.sample
  // Different confidence scores can yield different estimates for one contact.
  let contact = hit.raw_contact_us.unwrap_or(hit.pts_us)
  let previous = self.hit.raw_contact_us.unwrap_or(self.hit.pts_us)
  guard self.id != id &&
    prior.class_id == sample.class_id &&
    self.hit.direction == hit.direction &&
    hit.before_seq <= prior.seq &&
    (contact - previous).abs() <= 2L * DENSE_STEP_US else {
    return false
  }
  let a = prior.box
  let b = sample.box
  let w = a.x2().min(b.x2()) - a.x1().max(b.x1())
  let h = a.y2().min(b.y2()) - a.y1().max(b.y1())
  guard w > 0.0 && h > 0.0 else { return false }
  let first = (a.x2() - a.x1()) * (a.y2() - a.y1())
  let second = (b.x2() - b.x1()) * (b.y2() - b.y1())
  let intersection = w * h
  intersection >= 0.8 * first.min(second) &&
  intersection >= 0.45 * (first + second - intersection)
}

///|
/// At the start of a recording the available approach can be shorter
/// than one second. Require a continuous, visible approach, a sustained
/// exit and expansion in both dimensions as the vehicle comes closer.
fn PassageLine::approaching_camera(
  self : PassageLine,
  sample : PassageSample,
  crossing : Crossing,
  horizontal : Bool,
  alignment : Double,
  first_seq : Int32,
) -> Bool {
  guard horizontal &&
    alignment > 0.0 &&
    self.samples >= 6 &&
    self.approach is Some(start) &&
    start.seq == first_seq &&
    self.first_exit is Some(exit) &&
    crossing.pts_us - start.pts_us >= 500_000L &&
    sample.pts_us - crossing.pts_us >= 600_000L &&
    sample.pts_us - start.pts_us >= 1_500_000L &&
    sample.w >= 1.25 * start.w &&
    sample.h >= 1.25 * start.h else {
    return false
  }
  let span = (start.h + sample.h) * 0.5
  let motion = sample.cy - start.cy
  motion >= 0.25 * span &&
  motion - (sample.h - start.h) * 0.5 >= span / 16.0 &&
  sample.cy - exit.cy >= span / 8.0
}
