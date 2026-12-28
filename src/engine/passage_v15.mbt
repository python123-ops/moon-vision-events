///|
/// Two 100 ms steps are the longest interval available to a v14 crop.
/// Use the same time budget at 20 fps and above, retaining only the
/// measured box immediately before the intersection on this path.
const CROP_STEP_US : Int64 = 50_000L

///|
fn LineRule::advance_crop(
  self : LineRule,
  frame : DetectionFrame,
  retained : PassageSample?,
  previous : PassageSample,
  sample : PassageSample,
  contact : Crossing,
) -> PassageSample? {
  guard self.start[1] == self.end[1] &&
    sample.seq - previous.seq == 1 &&
    sample.pts_us - previous.pts_us <= CROP_STEP_US &&
    previous.score >= 0.5 &&
    sample.score >= 0.5 &&
    previous.visible_height(frame) &&
    sample.visible_height(frame) &&
    sample.w < previous.w else {
    return None
  }
  let first = previous.seq == contact.before_seq
  let before = if first {
    previous
  } else {
    guard retained is Some(origin) && origin.seq == contact.before_seq else {
      return None
    }
    origin
  }
  if sample.pts_us - before.pts_us > 2L * DENSE_STEP_US {
    return None
  }
  let right = frame.width.to_double() - 1.0
  let leftward = sample.box.x1() <= 1.0 &&
    (first || previous.box.x1() <= 1.0) &&
    sample.cx < previous.cx
  let rightward = sample.box.x2() >= right &&
    (first || previous.box.x2() >= right) &&
    sample.cx > previous.cx
  // A pause, reversal or return from the crop breaks this evidence.
  let toward = sample.cy + 0.5 * sample.h - self.start[1]
  if (leftward || rightward) &&
    toward * (sample.box.y1() - previous.box.y1()) > 0.0 {
    Some(before)
  } else {
    None
  }
}
