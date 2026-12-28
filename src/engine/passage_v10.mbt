///|
/// Short intervals give the matcher a second chance to verify a weak seed.
/// The existing sparse-frame policy still applies above this interval.
const DENSE_STEP_US : Int64 = 100_000L

///|
/// Index ambiguous observations once per frame, keeping matching quadratic.
/// A strong detection may overlap a second, low-confidence partial box.
fn competing_boxes(observations : Array[PassageSample]) -> Array[Bool] {
  observations.map(sample => {
    !sample.clipped &&
    sample.score >= 0.25 &&
    observations
    .iter()
    .any(other => {
      other.score < 0.25 &&
      other.class_id == sample.class_id &&
      other.distance2(sample) < 0.25
    })
  })
}

///|
/// Weak seeds have last priority. Only start a dense approach when a
/// nearby, stronger observation supports motion in an uncropped box.
/// The following frame must still pass the heading check.
fn Passage::dense_seed(
  self : Passage,
  next : PassageSample,
  cost : Double,
) -> Bool {
  self.latest.score >= 0.2 &&
  next.score >= 0.4 &&
  !self.latest.clipped &&
  !next.clipped &&
  cost < 0.0625 &&
  self.latest.distance2(next) >= 0.01 &&
  self.lines.iter().any(state => state.origin is Some(_))
}

///|
/// Six or more observed samples can support a slow approach. Require three
/// strong observations and aligned motion on both final steps. Schema 14
/// can use two exits when both box edges show substantial normal motion.
fn Passage::sustained_exit(
  self : Passage,
  start : PassageSample,
  sample : PassageSample,
  samples : Int32,
  alignment : Double,
  progress : Double,
  span : Double,
  deadline_us : Int64,
  paired_motion~ : Bool,
) -> Bool {
  let steps = sample.seq - start.seq
  let elapsed = sample.pts_us - start.pts_us
  steps >= 5 &&
  (samples >= 3 || paired_motion) &&
  elapsed <= deadline_us &&
  elapsed <= DENSE_STEP_US * steps.to_int64() &&
  progress >= 0.4 * span &&
  alignment > 0.0 &&
  !start.clipped &&
  !sample.clipped &&
  !self.latest.clipped &&
  self.latest.score >= 0.25 &&
  self.previous is Some(earlier) &&
  earlier.score >= 0.25 &&
  !earlier.clipped
}
