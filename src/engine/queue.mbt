///|
/// Optional per-region policy for queues of stationary vehicles. Ignore
/// rectangles use normalized box centres. A zero hold enables masks alone.
#derive(ToJson)
pub(all) struct QueueRule {
  hold_ms : Int32
  exclude_centers_xyxy : Array[Array[Double]]
}

///|
pub extend QueueRule with ToJson::{to_json}

///|
pub impl FromJson for QueueRule with fn from_json(value, path) {
  guard value is Object(fields) &&
    fields.length() == 2 &&
    value
    is { "hold_ms": Number(duration, ..), "exclude_centers_xyxy": zones, .. } &&
    0.0 <= duration &&
    duration <= 500.0 &&
    duration.to_int().to_double() == duration else {
    raise @json.JsonDecodeError(
      (path, "queue expects integer hold_ms (0..500) and exclude_centers_xyxy"),
    )
  }
  {
    hold_ms: duration.to_int(),
    exclude_centers_xyxy: @json.from_json(
      zones,
      path=path.add_key("exclude_centers_xyxy"),
    ),
  }
}

///|
pub extend QueueRule with FromJson::{from_json}

///|
fn QueueRule::validate(self : QueueRule) -> Unit raise VisionError {
  guard self.hold_ms >= 0 &&
    self.hold_ms <= 500 &&
    self.exclude_centers_xyxy.length() <= 16 else {
    raise Invalid(
      "invalid queue hold time or more than 16 exclusion rectangles",
    )
  }
  for zone in self.exclude_centers_xyxy {
    guard zone is [l, t, r, b] &&
      0.0 <= l &&
      l < r &&
      r <= 1.0 &&
      0.0 <= t &&
      t < b &&
      b <= 1.0 else {
      raise Invalid("queue exclusion requires normalized xyxy coordinates")
    }
  }
}

///|
fn QueueRule::excluded(
  self : QueueRule,
  frame : DetectionFrame,
  box : @mbmot.BoundingBox,
) -> Bool {
  let x = (box.x1() + box.x2()) / (2.0 * frame.width.to_double())
  let y = (box.y1() + box.y2()) / (2.0 * frame.height.to_double())
  self.exclude_centers_xyxy
  .iter()
  .any(rect => rect[0] <= x && x < rect[2] && rect[1] <= y && y < rect[3])
}

///|
/// Apply the same strict bottom-centre polygon test to untracked detections.
/// A point on any segment provides no new evidence.
fn RegionRule::queue_interior(
  self : RegionRule,
  x : Double,
  y : Double,
) -> Bool {
  let mut a = self.vertices[self.vertices.length() - 1]
  let mut inside = false
  for b in self.vertices {
    let side = (b[0] - a[0]) * (y - a[1]) - (b[1] - a[1]) * (x - a[0])
    if side.abs() <= 1.0e-12 &&
      a[0].min(b[0]) <= x &&
      x <= a[0].max(b[0]) &&
      a[1].min(b[1]) <= y &&
      y <= a[1].max(b[1]) {
      return false
    }
    if (a[1] > y) != (b[1] > y) && (side > 0.0) == (b[1] > a[1]) {
      inside = !inside
    }
    a = b
  }
  inside
}

///|
priv struct QueueSeed {
  reference : @mbmot.Detection
  observations : Int32
  first_us : Int64
}

///|
priv struct QueueMemory {
  pts_us : Int64
  seeds : Array[QueueSeed]
  confirmed : QueueSeed?
  until_us : Int64
}

///|
fn queue_iou(a : @mbmot.BoundingBox, b : @mbmot.BoundingBox) -> Double {
  let w = a.x2().min(b.x2()) - a.x1().max(b.x1())
  let h = a.y2().min(b.y2()) - a.y1().max(b.y1())
  if w <= 0.0 || h <= 0.0 {
    return 0.0
  }
  let area = (a.x2() - a.x1()) * (a.y2() - a.y1()) +
    (b.x2() - b.x1()) * (b.y2() - b.y1())
  w * h / (area - w * h)
}

///|
/// Compare to the original box of the run, not a drifting last observation.
fn stationary(a : @mbmot.Detection, b : @mbmot.Detection) -> Bool {
  if a.class_id() != b.class_id() {
    return false
  }
  let (ax, ay, aw, ah) = a.bbox().to_cxcywh()
  let (bx, by, bw, bh) = b.bbox().to_cxcywh()
  (ax - bx).abs() <= aw.min(bw) / 8.0 &&
  (ay - by).abs() <= ah.min(bh) / 8.0 &&
  queue_iou(a.bbox(), b.bbox()) >= 0.65
}

///|
/// This state supports a lower bound of one vehicle, never an additional
/// count. Several boxes in the same frame cannot confirm each other.
fn QueueRule::observe(
  self : QueueRule,
  region : RegionRule,
  previous : QueueMemory?,
  frame : DetectionFrame,
  detections : Array[@mbmot.Detection],
  required : Int32,
) -> QueueMemory {
  let now = frame.pts_us
  let span = self.hold_ms.to_int64() * 1000L
  let seeds = []
  let mut confirmed = None
  let mut until_us = 0L
  let mut contradicted = false
  let mut renewed = false
  if previous is Some(old) && now <= old.until_us {
    confirmed = old.confirmed
    until_us = old.until_us
  }
  let mut candidate : QueueSeed? = None
  for d in detections {
    let (x, y) = frame.bottom_center(d.bbox())
    let eligible = region.queue_interior(x, y) &&
      !self.excluded(frame, d.bbox())
    if confirmed is Some(active) && d.class_id() == active.reference.class_id() {
      let reference = active.reference
      if eligible && stationary(reference, d) {
        renewed = true
      } else if queue_iou(reference.bbox(), d.bbox()) >= 0.5 {
        contradicted = true
      }
    }
    if !eligible {
      continue
    }
    let mut seed : QueueSeed = { reference: d, observations: 1, first_us: now, }
    if previous is Some(old) && now - old.pts_us <= span {
      for item in old.seeds {
        if item.observations >= seed.observations &&
          stationary(item.reference, d) {
          seed = {
            ..item,
            observations: (item.observations + 1).min(required),
          }
        }
      }
    }
    // Only a detection strong enough to initialize a track can start a run.
    // A weaker box must corroborate the same stationary reference.
    if seed.observations == 1 &&
      d.score() < @mbmot.TrackerConfig::default().new_track_threshold() {
      continue
    }
    seeds.push(seed)
    if seed.observations >= required &&
      (
        candidate is None ||
        (
          candidate is Some(best) &&
          best.reference.score() < seed.reference.score()
        )
      ) {
      candidate = Some(seed)
    }
  }
  // A fleeting pair must not earn the same extension as a vehicle stopped
  // for a full hold period. Never extend beyond the observed stationary span.
  if renewed && confirmed is Some(active) {
    until_us = now + span.min(now - active.first_us)
  } else if candidate is Some(next) {
    confirmed = Some(next)
    until_us = now + span.min(now - next.first_us)
  } else if contradicted {
    confirmed = None
    until_us = 0L
  }
  { pts_us: now, seeds, confirmed, until_us, }
}

///|
/// Leave crossings and all other regions on their existing path. The previous
/// observation owns the interval. A new detection cannot backdate a hold.
/// Only complete intervals within the deadline can be supported.
fn CameraSession::advance_queues(
  self : CameraSession,
  regions : Array[RegionRule],
  frame : DetectionFrame,
  detections : Array[@mbmot.Detection],
  tracks : Array[@mbmot.Track],
  spatial : @analytics.AnalyticsFrame,
  interval : Array[(Int32, Int32)],
  required : Int32,
) -> Unit {
  guard regions.iter().any(r => r.queue is Some(_)) else { return }
  let visible = Map([])
  for track in tracks {
    visible[track.track_id()] = track.bbox()
  }
  let occupants = spatial.occupants()
  for region in regions {
    guard region.queue is Some(rule) else { continue }
    let mut total = 0
    for occupant in occupants {
      if occupant.region_id() == region.id &&
        visible.get(occupant.track_id()) is Some(box) &&
        !rule.excluded(frame, box) {
        total += 1
      }
    }
    for i, pair in self.counts {
      if pair.0 == region.id {
        self.counts[i] = (region.id, total)
        break
      }
    }
    if rule.hold_ms == 0 {
      continue
    }
    let previous = self.queues.get(region.id)
    if previous is Some(old) &&
      old.confirmed is Some(_) &&
      frame.pts_us <= old.until_us {
      for i, pair in interval {
        if pair.0 == region.id && pair.1 == 0 {
          interval[i] = (region.id, 1)
          break
        }
      }
    }
    self.queues[region.id] = rule.observe(
      region, previous, frame, detections, required,
    )
  }
}
