///|
priv struct TimedLineState {
  path : FiniteLineState
  settled_left : Bool?
  pending : Crossing?
  outside_since_us : Int64?
  outside_samples : Int32
}

///|
priv enum CrossingState {
  FrameCount(FiniteLineState)
  ElapsedTime(TimedLineState)
}

///|
fn TimedLineState::new(
  path : FiniteLineState,
  settled_left : Bool?,
) -> TimedLineState {
  {
    path,
    settled_left,
    pending: None,
    outside_since_us: None,
    outside_samples: 0,
  }
}

///|
fn LineRule::advance_timed(
  self : LineRule,
  point : Anchor,
  last : TimedLineState?,
  stable_frames : Int32,
) -> (TimedLineState, Crossing?) {
  let previous = match last {
    Some(state) if state.path.latest.seq + 1 == point.seq => Some(state)
    _ => None
  }
  // Check the finite segment as soon as the path changes sides.
  let (path, crossing) = self.advance(
    point,
    previous.map(state => state.path),
    1,
  )
  let left = point.side > 0.0
  let on_line = point.on_line()
  let dx = self.end[0] - self.start[0]
  let dy = self.end[1] - self.start[1]
  // Compare squared distances in normalized image coordinates with a 1% half-width.
  let outside = !on_line &&
    point.side * point.side > 0.0001 * (dx * dx + dy * dy)
  guard previous is Some(state) && state.settled_left is Some(settled_left) else {
    return (
      TimedLineState::new(path, if outside { Some(left) } else { None }),
      None,
    )
  }
  if !on_line && left == settled_left {
    return (TimedLineState::new(path, Some(settled_left)), None)
  }
  let pending = match crossing {
    Some(_) => crossing
    None => state.pending
  }
  if !outside {
    return (
      { ..state, path, pending, outside_since_us: None, outside_samples: 0, },
      None,
    )
  }
  let since_us = state.outside_since_us.unwrap_or(point.pts_us)
  let samples = state.outside_samples + 1
  // Match the elapsed observation time of the same number of samples at 5 fps.
  let minimum_us = (stable_frames - 1).to_int64() * 200_000L
  if samples >= stable_frames && point.pts_us - since_us >= minimum_us {
    return (TimedLineState::new(path, Some(left)), pending)
  }
  (
    {
      ..state,
      path,
      pending,
      outside_since_us: Some(since_us),
      outside_samples: samples,
    },
    None,
  )
}

///|
fn LineRule::advance_for_bundle(
  self : LineRule,
  point : Anchor,
  last : CrossingState?,
  bundle : Bundle,
) -> (CrossingState, Crossing?) {
  if bundle.schema_version >= 3 {
    let previous = match last {
      Some(ElapsedTime(state)) => Some(state)
      _ => None
    }
    let (state, crossing) = self.advance_timed(
      point,
      previous,
      bundle.stable_frames,
    )
    (ElapsedTime(state), crossing)
  } else {
    let previous = match last {
      Some(FrameCount(state)) => Some(state)
      _ => None
    }
    let (state, crossing) = self.advance(point, previous, bundle.stable_frames)
    (FrameCount(state), crossing)
  }
}
