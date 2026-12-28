///|
/// A queued vehicle may have a weak approach but emerge clearly after
/// crossing. Count only motion measured after an actual intersection.
priv struct MeasuredExit {
  first : PassageSample
  strong : Int32
  advancing : Int32
  steady : SteadyExit?
}

///|
fn PassageLine::measure_exit(
  self : PassageLine,
  path : Passage,
  sample : PassageSample,
  origin : PassageSample,
  contact : Crossing,
  version : Int32,
) -> MeasuredExit? {
  let prev = path.latest
  guard origin.score >= 0.25 &&
    !origin.clipped &&
    contact.pts_us - origin.pts_us >= 2_000_000L &&
    prev.seq + 1 == sample.seq &&
    prev.score >= 0.25 &&
    sample.score >= 0.25 &&
    !sample.clipped &&
    !prev.clipped &&
    sample.pts_us - prev.pts_us <= DENSE_STEP_US &&
    sample.distance2(prev) <= 0.0625 else {
    return None
  }
  // Once a step breaks continuity, the same contact cannot start a new run.
  let current = if prev.seq == contact.before_seq {
    { first: sample, strong: 0, advancing: 0, steady: None, }
  } else {
    guard self.departure is Some(old) else { return None }
    old
  }
  let sign = if current.first.box.y2() > origin.box.y2() { 1.0 } else { -1.0 }
  let span = (sample.h + prev.h) * 0.5
  let shift = sign * (sample.cy - prev.cy)
  // Allow small localization errors but reject a reversal of either edge.
  guard shift - (sample.h - prev.h).abs() * 0.5 >= -span / 32.0 &&
    sample.h >= current.first.h * 0.8 &&
    sample.h <= current.first.h * 1.25 &&
    sample.w >= current.first.w * 0.8 &&
    sample.w <= current.first.w * 1.25 else {
    return None
  }
  let moving = sample.seq > current.first.seq && shift >= span / 128.0
  Some({
    first: current.first,
    steady: if version >= 18 {
      current.follow_exit(sample, shift, sign * (sample.h - prev.h) * 0.5, span)
    } else {
      None
    },
    strong: if sample.score >= 0.5 {
      current.strong + 1
    } else {
      0
    },
    advancing: if moving {
      current.advancing + 1
    } else {
      current.advancing
    },
  })
}

///|
/// Require translation of both edges across the whole approach and again
/// after the first exit. A single jump or a growing box cannot supply it.
fn MeasuredExit::corroborated(
  self : MeasuredExit,
  origin : PassageSample,
  sample : PassageSample,
  alignment : Double,
) -> Bool {
  let start = self.first
  let span = (sample.h + start.h) * 0.5
  let sign = if start.box.y2() > origin.box.y2() { 1.0 } else { -1.0 }
  let shift = sign * (sample.cy - start.cy)
  let total = sign * (sample.cy - origin.cy)
  self.strong >= 4 &&
  self.advancing >= 6 &&
  alignment > 0.0 &&
  sample.seq - start.seq >= 8 &&
  sample.pts_us - start.pts_us >= 600_000L &&
  shift >= span / 6.0 &&
  shift - (sample.h - start.h).abs() * 0.5 >= span / 8.0 &&
  total >= (sample.h + origin.h) / 6.0 &&
  total - (sample.h - origin.h).abs() * 0.5 >= (sample.h + origin.h) / 12.0
}
