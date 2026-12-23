///|
priv struct MotionAnchor {
  x : Double
  y : Double
  active_until_us : Int64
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
fn MotionRule::applies(self : MotionRule, x : Double, y : Double) -> Bool {
  guard self.zones_xyxy is Some(zones) else { return true }
  zones
  .iter()
  .any(zone => zone[0] <= x && x <= zone[2] && zone[1] <= y && y <= zone[3])
}

///|
fn MotionRule::observe(
  self : MotionRule,
  previous : MotionAnchor?,
  x : Double,
  y : Double,
  pts_us : Int64,
) -> MotionAnchor {
  guard previous is Some(anchor) else { return { x, y, active_until_us: 0L, } }
  let dx = x - anchor.x
  let dy = y - anchor.y
  let distance_sq = dx * dx + dy * dy
  let threshold_sq = self.min_displacement * self.min_displacement
  // Normalizing pixel coordinates separately can round an exact threshold down.
  if distance_sq == 0.0 || distance_sq < threshold_sq * (1.0 - 1.0e-12) {
    return anchor
  }
  { x, y, active_until_us: pts_us + self.hold_ms.to_int64() * 1000L, }
}

///|
fn CameraSession::region_counts(
  self : CameraSession,
  regions : Array[RegionRule],
  frame : DetectionFrame,
  tracks : Array[@mbmot.Track],
  spatial : @analytics.AnalyticsFrame,
) -> Array[(Int32, Int32)] {
  let counts = spatial.region_counts()
  guard regions.iter().any(region => region.motion is Some(_)) else {
    return counts.map(region => (region.region_id(), region.current_occupancy()))
  }
  let filtered : Map[Int32, Int32] = Map([])
  let inside = Map([])
  for occupant in spatial.occupants() {
    inside[(occupant.region_id(), occupant.track_id())] = ()
  }
  let next = Map([])
  // Learn motion before entry. Retaining only visible tracks breaks evidence on loss.
  for region in regions {
    guard region.motion is Some(rule) else { continue }
    filtered[region.id] = 0
    for track in tracks {
      let key = (region.id, track.track_id())
      let (x, y) = frame.bottom_center(track.bbox())
      let anchor = rule.observe(self.motion.get(key), x, y, frame.pts_us)
      next[key] = anchor
      if inside.contains(key) &&
        (frame.pts_us < anchor.active_until_us || !rule.applies(x, y)) {
        filtered[region.id] = filtered[region.id] + 1
      }
    }
  }
  self.motion = next
  counts.map(region => {
    let id = region.region_id()
    (id, filtered.get(id).unwrap_or(region.current_occupancy()))
  })
}
