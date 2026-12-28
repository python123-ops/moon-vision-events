///|
/// Count progress of each edge separately. Cap the credit per step but
/// subtract any reverse motion in full, so one jump cannot establish travel.
priv struct SteadyExit {
  top : Double
  bottom : Double
  // Consecutive strong scores immediately before the latest moderate one.
  prior_strong : Int32
}

///|
fn MeasuredExit::follow_exit(
  self : MeasuredExit,
  sample : PassageSample,
  shift : Double,
  half_delta : Double,
  span : Double,
) -> SteadyExit? {
  guard sample.score >= 0.4 else { return None }
  if sample.seq == self.first.seq {
    return Some({ top: 0.0, bottom: 0.0, prior_strong: 0, })
  }
  guard self.steady is Some(old) else { return None }
  let cap = span / 32.0
  Some({
    top: old.top + (shift - half_delta).min(cap),
    bottom: old.bottom + (shift + half_delta).min(cap),
    prior_strong: if sample.score < 0.5 {
      self.strong
    } else {
      old.prior_strong
    },
  })
}

///|
/// Accept one moderate score in the last four samples only when the final
/// observation is strong and both edges show sustained displacement.
fn MeasuredExit::steady_exit(
  self : MeasuredExit,
  origin : PassageSample,
  sample : PassageSample,
  alignment : Double,
) -> Bool {
  guard self.steady is Some(motion) &&
    self.strong > 0 &&
    self.strong + motion.prior_strong >= 3 &&
    self.advancing >= 6 &&
    alignment > 0.0 &&
    sample.seq - self.first.seq >= 8 &&
    sample.pts_us - self.first.pts_us >= 600_000L else {
    return false
  }
  let start = self.first
  let sign = if start.box.y2() > origin.box.y2() { 1.0 } else { -1.0 }
  let span = (sample.h + start.h) * 0.5
  let total = sign * (sample.cy - origin.cy)
  motion.top.min(motion.bottom) >= 3.0 * span / 32.0 &&
  sign * (sample.cy - start.cy) >= span / 8.0 &&
  total - (sample.h - origin.h).abs() * 0.5 >= (sample.h + origin.h) / 8.0
}
