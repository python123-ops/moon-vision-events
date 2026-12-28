///|
/// A stopped vehicle can straddle the line for many frames before moving.
/// Keep the original intersection for confirmation and deadline checks.
/// Estimate a departure time only after two measured clearance crossings.
priv enum DepartureClock {
  Near
  Leaving
  HalfClear(Int64)
  Estimated(Int64)
  Original
}

///|
fn DepartureClock::advance(
  self : DepartureClock,
  previous : Anchor,
  current : Anchor,
  crossing : Crossing,
  prior_span : Double,
  span : Double,
) -> DepartureClock {
  if self is Original || previous.on_line() {
    return Original
  }
  let before = if previous.side * current.side < 0.0 {
    0.0
  } else {
    previous.side.abs() / prior_span
  }
  let depth = current.side.abs() / span
  fn reached(level : Double) -> Int64 {
    previous.interpolate_time(current, (level - before) / (depth - before))
  }
  match self {
    Near => {
      if depth < 1.0 / 32.0 {
        return Near
      }
      // Reject fast passages and jumps from the noise band to half clearance.
      if previous.pts_us - crossing.pts_us >= 400_000L && depth < 0.0625 {
        Leaving
      } else {
        Original
      }
    }
    Leaving =>
      if depth < 1.0 / 32.0 || depth >= 0.125 {
        Original
      } else if depth < 0.0625 {
        Leaving
      } else {
        HalfClear(reached(0.0625))
      }
    HalfClear(first) => {
      if depth < 0.0625 {
        return Original
      }
      if depth < 0.125 {
        return self
      }
      let interval = reached(0.125) - first
      let estimate = first - interval
      if interval >= 2L * DENSE_STEP_US && estimate > crossing.pts_us {
        Estimated(estimate)
      } else {
        Original
      }
    }
    Estimated(_) => if depth >= 0.125 { self } else { Original }
    Original => Original
  }
}

///|
fn DepartureClock::apply(self : DepartureClock, hit : Crossing) -> Crossing {
  match self {
    Estimated(time) =>
      { ..hit, pts_us: time, raw_contact_us: Some(hit.pts_us), }
    _ => hit
  }
}
