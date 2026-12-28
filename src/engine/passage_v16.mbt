///|
/// A segment can open with a vehicle already inside the clearance band.
/// Retain a measured first-step intersection only while both horizontal
/// edges keep moving across the line in consecutive strong observations.
priv struct OpeningExit {
  start : PassageSample
  first_exit : PassageSample
  hit : Crossing
}

///|
fn LineRule::opening_exit(
  self : LineRule,
  prior : PassageLine,
  track : Passage,
  sample : PassageSample,
  hit : Crossing?,
  first_seq : Int32,
) -> OpeningExit? {
  let previous = track.latest
  guard self.start[1] == self.end[1] &&
    previous.seq + 1 == sample.seq &&
    track.strong_step(sample) &&
    previous.distance2(sample) <= 0.25 else {
    return None
  }
  let y = self.start[1]
  let exit = match prior.opening {
    Some(exit) => exit
    None => {
      guard prior.origin is None &&
        previous.seq == first_seq &&
        hit is Some(contact) &&
        (previous.cy + previous.h * 0.5 - y).abs() >= previous.h / 32.0 &&
        (sample.cy + sample.h * 0.5 - y).abs() >= sample.h / 32.0 else {
        return None
      }
      // Exclude glancing contacts near either endpoint.
      let lo = self.start[0].min(self.end[0])
      let hi = self.start[0].max(self.end[0])
      let margin = (previous.w + sample.w) / 16.0
      guard previous.cx.min(sample.cx) >= lo + margin &&
        previous.cx.max(sample.cx) <= hi - margin else {
        return None
      }
      { start: previous, first_exit: sample, hit: contact, }
    }
  }
  let sign = if exit.start.cy + exit.start.h * 0.5 < y { 1.0 } else { -1.0 }
  guard sample.pts_us - exit.start.pts_us <= 600_000L &&
    sign * (sample.box.y1() - previous.box.y1()) > 0.0 &&
    sign * (sample.box.y2() - previous.box.y2()) > 0.0 else {
    return None
  }
  Some(exit)
}

///|
fn OpeningExit::confirmed(
  self : OpeningExit,
  sample : PassageSample,
  stable : Int32,
) -> Bool {
  let a = self.start
  let span = (sample.h + a.h) * 0.5
  let displacement = (sample.cy - a.cy).abs()
  sample.seq - a.seq >= stable.max(3) &&
  // A single large displacement followed by jitter is insufficient.
  (sample.cy - self.first_exit.cy).abs() >= 0.25 * span &&
  displacement >= 0.5 * span &&
  displacement - (sample.h - a.h).abs() * 0.5 >= 0.25 * span
}
