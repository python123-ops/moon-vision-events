///|
/// Track the uninterrupted part of a high-confidence approach. A weak or
/// clipped box breaks the run on both sides of that observation.
fn Passage::strong_step(self : Passage, next : PassageSample) -> Bool {
  next.pts_us - self.latest.pts_us <= DENSE_STEP_US &&
  self.latest.score >= 0.5 &&
  next.score >= 0.5 &&
  !self.latest.clipped &&
  !next.clipped
}

///|
/// A vehicle waiting close to the line may travel less than one box length
/// before the confirmation deadline. Keep the measured intersection time.
/// Require a full second of approach and sustained motion on the far side.
fn PassageLine::slow_departure(
  self : PassageLine,
  sample : PassageSample,
  crossing : Crossing,
  alignment : Double,
  left : Bool,
  dx : Double,
  dy : Double,
) -> Bool {
  guard self.samples >= 6 &&
    alignment > 0.0 &&
    self.approach is Some(start) &&
    self.first_exit is Some(exit) &&
    sample.pts_us - crossing.pts_us >= 400_000L &&
    crossing.pts_us - start.pts_us >= 1_000_000L else {
    return false
  }
  fn normal(from : PassageSample) -> Double {
    let delta = dx * (sample.cy - from.cy) - dy * (sample.cx - from.cx)
    if left {
      delta
    } else {
      -delta
    }
  }
  fn span(from : PassageSample) -> Double {
    (dx.abs() * (sample.h + from.h) + dy.abs() * (sample.w + from.w)) * 0.5
  }
  // A step between two stationary positions followed by tiny jitter cannot
  // supply the required motion after the first observed exit.
  let progress = normal(start)
  let mean_span = span(start)
  // The top and bottom centres have displacements progress ± dx * dh / 2.
  progress >= 0.25 * mean_span &&
  progress - (dx * (sample.h - start.h)).abs() * 0.5 >= 0.125 * mean_span &&
  normal(exit) >= 0.0625 * span(exit)
}
