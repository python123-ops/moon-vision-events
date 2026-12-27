///|
priv struct MotionStep {
  dx : Double
  dy : Double
  expires_us : Int64
}

///|
/// The dot product must be positive and at least as large as the absolute
/// cross product. This bounds the turn to 45 degrees without trigonometry.
fn MotionStep::continues(
  self : MotionStep,
  dx : Double,
  dy : Double,
  pts_us : Int64,
) -> Bool {
  let dot = self.dx * dx + self.dy * dy
  pts_us < self.expires_us &&
  dot > 0.0 &&
  dot >= (self.dx * dy - self.dy * dx).abs()
}

///|
priv struct MotionAnchor {
  x : Double
  y : Double
  active_until_us : Int64
  pending : MotionStep?
  outside_frames : Int32
}

///|
fn MotionRule::validate(self : MotionRule) -> Unit raise VisionError {
  guard self.min_displacement > 0.0 &&
    self.min_displacement <= 1.0 &&
    self.hold_ms >= 1 &&
    self.hold_ms <= 3_600_000 else {
    raise Invalid("invalid region motion displacement or hold time")
  }
  if self.zones_xyxy is Some(zones) {
    guard zones.length() >= 1 && zones.length() <= 16 else {
      raise Invalid("expected 1 to 16 motion zones")
    }
    for zone in zones {
      guard zone is [left, top, right, bottom] &&
        0.0 <= left &&
        left < right &&
        right <= 1.0 &&
        0.0 <= top &&
        top < bottom &&
        bottom <= 1.0 else {
        raise Invalid("motion zones require normalized xyxy rectangles")
      }
    }
  }
}

///|
fn MotionRule::applies(
  self : MotionRule,
  x : Double,
  y : Double,
  margin~ : Double = 0.0,
) -> Bool {
  guard self.zones_xyxy is Some(zones) else { return true }
  zones
  .iter()
  .any(zone => {
    zone[0] - margin <= x &&
    x <= zone[2] + margin &&
    zone[1] - margin <= y &&
    y <= zone[3] + margin
  })
}

///|
fn MotionRule::observe(
  self : MotionRule,
  previous : MotionAnchor?,
  x : Double,
  y : Double,
  pts_us : Int64,
  confirm~ : Bool = false,
  hysteresis~ : Bool = false,
) -> MotionAnchor {
  // A brief excursion across a motion-zone edge must not bypass the filter
  // while the spatial analyzer still considers this track inside the region.
  // Enter at the configured boundary. Only a track already under the
  // motion filter must clear an extra displacement before beginning exit.
  let margin = if hysteresis && previous is Some({ outside_frames: 0, .. }) {
    self.min_displacement
  } else {
    0.0
  }
  let outside_frames = if self.applies(x, y, margin~) {
    0
  } else {
    previous.map(anchor => anchor.outside_frames).unwrap_or(0) + 1
  }
  guard previous is Some(anchor) else {
    return { x, y, active_until_us: 0L, pending: None, outside_frames, }
  }
  let dx = x - anchor.x
  let dy = y - anchor.y
  let distance_sq = dx * dx + dy * dy
  let threshold_sq = self.min_displacement * self.min_displacement
  // Normalizing pixel coordinates separately can round an exact threshold down.
  if distance_sq == 0.0 || distance_sq < threshold_sq * (1.0 - 1.0e-12) {
    return { ..anchor, outside_frames, }
  }
  let expires_us = pts_us + self.hold_ms.to_int64() * 1000L
  if !confirm {
    return { x, y, active_until_us: expires_us, pending: None, outside_frames, }
  }
  // A single box jump and the return jump cannot confirm each other.
  // A turn can begin a new pair but never shortens an existing hold.
  let active_until_us = match anchor.pending {
    Some(step) if step.continues(dx, dy, pts_us) => expires_us
    _ => anchor.active_until_us
  }
  {
    x,
    y,
    active_until_us,
    pending: Some({ dx, dy, expires_us, }),
    outside_frames,
  }
}

///|
/// Keep the last visible observation for each independent region and track.
/// A positive dwell counts frames since the first confirmed in-region sample.
priv struct MotionSample {
  anchor : MotionAnchor
  dwell : Int32
  eligible : Bool
}

///|
/// Reconcile only the interval ending at this observation. MBMOT includes
/// the candidate frames in dwell, so an exact span excludes interrupted
/// confirmations and boundary points. No earlier interval is rewritten.
fn MotionSample::interval_delta(
  self : MotionSample,
  current : MotionSample,
  exit_dwell : Int32?,
  stable : Int32,
) -> Int32 {
  guard stable >= 2 else { return 0 }
  let was_inside = self.dwell > 0
  let counted = was_inside && self.eligible
  if exit_dwell is Some(completed) &&
    counted &&
    self.dwell - completed == stable - 1 {
    return -1
  }
  // A newly confirmed motion step is never projected backwards. Both
  // samples must already qualify, or jointly confirm leaving a motion zone.
  let eligible = self.eligible ||
    (
      self.anchor.outside_frames == stable - 1 &&
      current.anchor.outside_frames == stable
    )
  if !counted &&
    eligible &&
    current.eligible &&
    current.dwell > 0 &&
    (was_inside || current.dwell == stable) {
    return 1
  }
  0
}

///|
/// Consume the prior counts and stage the next observation. Even if a track
/// disappears, its last confirmed count still covers the preceding interval.
fn CameraSession::advance_regions(
  self : CameraSession,
  bundle : Bundle,
  regions : Array[RegionRule],
  frame : DetectionFrame,
  tracks : Array[@mbmot.Track],
  spatial : @analytics.AnalyticsFrame,
) -> Array[(Int32, Int32)] {
  let interval = self.counts
  let counts = spatial.region_counts()
  guard regions.iter().any(region => region.motion is Some(_)) else {
    self.counts = counts.map(region => {
      (region.region_id(), region.current_occupancy())
    })
    return interval
  }
  let confirm = bundle.schema_version >= 8
  let reconcile = bundle.schema_version >= 9
  let leave_frames = if confirm { bundle.stable_frames } else { 1 }
  let filtered : Map[Int32, Int32] = Map([])
  let corrections : Map[Int32, Int32] = Map([])
  let inside = Map([])
  for occupant in spatial.occupants() {
    inside[(occupant.region_id(), occupant.track_id())] = occupant.dwell_frames()
  }
  let exits = Map([])
  if reconcile {
    for event in spatial.events() {
      if event is RegionExited(region_id~, track_id~, dwell_frames~) {
        exits[(region_id, track_id)] = dwell_frames
      }
    }
  }
  let next = Map([])
  for region in regions {
    guard region.motion is Some(rule) else { continue }
    let mut total = 0
    let mut delta = 0
    for track in tracks {
      let key = (region.id, track.track_id())
      let (x, y) = frame.bottom_center(track.bbox())
      let previous = self.motion.get(key)
      let anchor = rule.observe(
        previous.map(sample => sample.anchor),
        x,
        y,
        frame.pts_us,
        confirm~,
        hysteresis=reconcile,
      )
      let sample : MotionSample = {
        anchor,
        dwell: inside.get(key).unwrap_or(0),
        eligible: frame.pts_us < anchor.active_until_us ||
        anchor.outside_frames >= leave_frames,
      }
      if sample.dwell > 0 && sample.eligible {
        total += 1
      }
      if reconcile && previous is Some(old) {
        delta += old.interval_delta(sample, exits.get(key), leave_frames)
      }
      next[key] = sample
    }
    filtered[region.id] = total
    if delta != 0 {
      corrections[region.id] = delta
    }
  }
  self.motion = next
  self.counts = counts.map(region => {
    let id = region.region_id()
    (id, filtered.get(id).unwrap_or(region.current_occupancy()))
  })
  for index, item in interval {
    let (id, count) = item
    if corrections.get(id) is Some(delta) {
      interval[index] = (id, count + delta)
    }
  }
  interval
}
