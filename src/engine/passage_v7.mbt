///|
/// A crop on a single lateral edge changes the horizontal centre. On a
/// horizontal rule the measured bottom still determines side and time.
fn PassageSample::visible_height(
  self : PassageSample,
  frame : DetectionFrame,
) -> Bool {
  self.box.y1() > 1.0 && self.box.y2() < frame.height.to_double() - 1.0
}

///|
fn LineRule::lateral_contact(
  self : LineRule,
  frame : DetectionFrame,
  a : PassageSample,
  b : PassageSample,
  hit : Crossing,
) -> Bool {
  guard self.start[1] == self.end[1] &&
    hit.before_seq == a.seq &&
    a.score >= 0.25 &&
    b.score >= 0.25 &&
    a.visible_height(frame) &&
    b.visible_height(frame) else {
    return false
  }
  let right = frame.width.to_double() - 1.0
  let left_only = a.box.x1() <= 1.0 &&
    b.box.x1() <= 1.0 &&
    a.box.x2() < right &&
    b.box.x2() < right
  let right_only = a.box.x2() >= right &&
    b.box.x2() >= right &&
    a.box.x1() > 1.0 &&
    b.box.x1() > 1.0
  left_only || right_only
}

///|
/// A growing or shrinking partial box can move its bottom across the rule
/// without moving the vehicle. Require both vertical bounds to advance by
/// the same one-eighth height used for clearance.
fn PassageSample::coherent_exit(
  self : PassageSample,
  next : PassageSample,
  frame : DetectionFrame,
) -> Bool {
  guard next.visible_height(frame) else { return false }
  let top = next.box.y1() - self.box.y1()
  let bottom = next.box.y2() - self.box.y2()
  let margin = (self.h + next.h) * frame.height.to_double() / 16.0
  top * bottom > 0.0 && top.abs() >= margin && bottom.abs() >= margin
}

///|
/// After a cut the first clear point may lie close to the rule. Keep a
/// second origin only when two consecutive observations support the
/// excursion. The nearer of the pair limits the effect of one outlier.
fn LineRule::supported_turn(
  self : LineRule,
  state : PassageLine,
  start : PassageSample,
  previous : PassageSample,
  sample : PassageSample,
  left : Bool,
) -> PassageSample? {
  guard start.score >= 0.25 &&
    previous.score >= 0.25 &&
    sample.score >= 0.25 &&
    !start.clipped &&
    !previous.clipped &&
    !sample.clipped else {
    return state.turn
  }
  let dx = self.end[0] - self.start[0]
  let dy = self.end[1] - self.start[1]
  let sign = if left { 1.0 } else { -1.0 }
  let base = state.turn.unwrap_or(start)
  fn gain(p : PassageSample) -> Double {
    sign * (dx * (p.cy - base.cy) - dy * (p.cx - base.cx))
  }
  let a = gain(previous)
  let b = gain(sample)
  if a > 0.0 &&
    b > 0.0 &&
    a + sign * dx * (previous.h - base.h) * 0.5 > 0.0 &&
    b + sign * dx * (sample.h - base.h) * 0.5 > 0.0 {
    Some(if a < b { previous } else { sample })
  } else {
    state.turn
  }
}
