///|
/// Track only the interval since the last matched label. A missing source
/// label, even between two sampled frames, ends the interval.
priv struct Trace {
  hit : Anchor
  misses : Array[Anchor]
}

///|
priv struct Diagnostics {
  mut sampled : Int32
  mut matched : Int32
  mut missed : Int32
  mut extra : Int32
  mut empty : Int32
  mut empty_with_detection : Int32
  mut interruptions : Int32
  mut with_overlap : Int32
  mut possible_foreground : Int32
  mut near_line : Int32
  mut near_line_foreground : Int32
  examples : Array[Json]
  empty_examples : Array[Json]
}

///|
fn box_iou(a : Array[Double], b : Array[Double]) -> Double {
  let w = a[2].min(b[2]) - a[0].max(b[0])
  let h = a[3].min(b[3]) - a[1].max(b[1])
  if w <= 0.0 || h <= 0.0 {
    return 0.0
  }
  let area_a = (a[2] - a[0]) * (a[3] - a[1])
  let area_b = (b[2] - b[0]) * (b[3] - b[1])
  w * h / (area_a + area_b - w * h)
}

///|
/// Each detection can account for at most one target. Break ties by
/// confidence, then track ID, then the detection's position in its frame.
fn assign_boxes(
  targets : Array[Label],
  detections : Array[@engine.Detection],
) -> Map[Int32, Int32] {
  let pairs : Array[(Double, Double, Int32, Int32)] = []
  for target in targets {
    for j, detection in detections {
      let iou = box_iou(target.xyxy, detection.xyxy)
      if iou >= 0.5 {
        pairs.push((-iou, -detection.score, target.track_id, j))
      }
    }
  }
  pairs.sort()
  let matched = Map([])
  let used = Array::make(detections.length(), false)
  for pair in pairs {
    let (_, _, id, j) = pair
    if !used[j] && !matched.contains(id) {
      used[j] = true
      matched[id] = j
    }
  }
  matched
}

///|
fn Sequence::in_region(self : Sequence, box : Array[Double]) -> Bool {
  let x = (box[0] + box[2]) / (2.0 * self.width.to_double())
  let y = box[3] / self.height.to_double()
  self.region[0] < x &&
  x < self.region[2] &&
  self.region[1] < y &&
  y < self.region[3]
}

///|
/// Empty-region evidence uses every submitted detection, independently of
/// box matching. A box may match a nearby vehicle just outside the region.
fn Diagnostics::check_region(
  self : Diagnostics,
  input : Sequence,
  index : Int32,
  frame : @engine.DetectionFrame,
) -> Unit {
  for label in input.frames[index].targets {
    if input.in_region(label.xyxy) {
      return
    }
  }
  self.empty += 1
  for detection in frame.detections {
    if input.in_region(detection.xyxy) {
      self.empty_with_detection += 1
      if self.empty_examples.length() < 20 {
        self.empty_examples.push({
          "frame_no": index + 1,
          "seq": frame.seq,
          "pts_us": frame.pts_us.to_double(),
          "detection": detection,
        })
      }
      break
    }
  }
}

///|
fn Diagnostics::record_break(
  self : Diagnostics,
  input : Sequence,
  id : Int32,
  trace : Trace,
  after : Anchor,
  period : Double,
) -> Unit {
  self.interruptions += 1
  let line = input.line[1]
  let mut near = false
  let mut witness = trace.misses[0]
  let mut best : Overlap? = None
  for point in trace.misses {
    if input.line[0] <= point.x &&
      point.x <= input.line[2] &&
      (point.y - line).abs() <= (point.height / 8.0).max(0.01) {
      near = true
    }
    if strongest_overlap(id, point, input.frames[point.index].targets)
      is Some(other) &&
      (best is None || (best is Some(prev) && other.prefer(prev))) {
      witness = point
      best = Some(other)
    }
  }
  if near {
    self.near_line += 1
  }
  let foreground = best is Some(other) && other.possible_foreground()
  if best is Some(_) {
    self.with_overlap += 1
  }
  if foreground {
    self.possible_foreground += 1
    if near {
      self.near_line_foreground += 1
    }
  }
  if self.examples.length() < 20 {
    self.examples.push({
      "track_id": id,
      "before_frame": trace.hit.index + 1,
      "after_frame": after.index + 1,
      "first_missed_frame": trace.misses[0].index + 1,
      "last_missed_frame": trace.misses[trace.misses.length() - 1].index + 1,
      "missed_samples": trace.misses.length(),
      "near_line": near,
      "possible_foreground": foreground,
      "witness": witness.evidence(best, period, line * input.height.to_double()),
    })
  }
}

///|
/// Align detections to labelled source frames by exact rounded timestamps.
/// Match boxes by class-independent IoU >= 0.5. Review only hit-to-hit
/// interruptions lasting at most one second on continuous manual tracks.
/// Unobserved frames never count as missed detections. The two evidence lists
/// are capped at twenty each. This review never adds events to an audit.
pub fn diagnose(labels : String, detections : String) -> Json raise {
  let input = Sequence::parse(labels)
  let period = 1_000_000.0 / input.fps.to_double()
  let width = input.width.to_double()
  let height = input.height.to_double()
  let stats : Diagnostics = {
    sampled: 0,
    matched: 0,
    missed: 0,
    extra: 0,
    empty: 0,
    empty_with_detection: 0,
    interruptions: 0,
    with_overlap: 0,
    possible_foreground: 0,
    near_line: 0,
    near_line_foreground: 0,
    examples: [],
    empty_examples: [],
  }
  let mut previous = -1
  let mut model = ""
  let mut active : Map[Int32, Trace] = Map([])
  for row in detections.split("\n") {
    let text = row.trim()
    if text.is_empty() {
      continue
    }
    guard @engine.parse_input(text.to_owned()) is Frame(frame) else {
      raise @engine.Invalid("split detection sessions at gaps before diagnosis")
    }
    if stats.sampled == 0 {
      model = frame.model_sha256
    }
    guard frame.camera_id == input.camera_id &&
      frame.session_id == input.session_id &&
      frame.width == input.width &&
      frame.height == input.height &&
      frame.model_sha256 == model &&
      frame.seq == stats.sampled + 1 else {
      raise @engine.Invalid(
        "inconsistent detection metadata or sequence at sample \{stats.sampled + 1}",
      )
    }
    let source = nearest(frame.pts_us.to_double() / period)
    guard source > previous.to_double() &&
      source < input.frames.length().to_double() &&
      nearest(source * period).to_int64() == frame.pts_us else {
      raise @engine.Invalid(
        "unaligned detection timestamp at sample \{frame.seq}",
      )
    }
    let index = source.to_int()
    let targets = input.frames[index].targets
    let matches = assign_boxes(targets, frame.detections)
    stats.sampled += 1
    stats.matched += matches.length()
    stats.missed += targets.length() - matches.length()
    stats.extra += frame.detections.length() - matches.length()
    stats.check_region(input, index, frame)
    // Keep continuity through skipped source frames without scoring them.
    for k = previous + 1; k < index && !active.is_empty(); k = k + 1 {
      let retained = Map([])
      for target in input.frames[k].targets {
        if active.get(target.track_id) is Some(trace) {
          retained[target.track_id] = trace
        }
      }
      active = retained
    }
    let next = Map([])
    for target in targets {
      let id = target.track_id
      let here = target.anchor(index, width, height)
      let hit = matches.contains(id)
      if active.get(id) is Some(trace) && index - trace.hit.index <= input.fps {
        if hit {
          if !trace.misses.is_empty() {
            stats.record_break(input, id, trace, here, period)
          }
        } else {
          trace.misses.push(here)
          next[id] = trace
        }
      }
      if hit {
        next[id] = { hit: here, misses: [], }
      }
    }
    active = next
    previous = index
  }
  guard stats.sampled > 0 else {
    raise @engine.Invalid("expected detection frames for diagnosis")
  }
  {
    "kind": "camera.diagnostics",
    "schema_version": 1,
    "camera_id": input.camera_id,
    "session_id": input.session_id,
    "model_sha256": model,
    "fps": input.fps,
    "source_frames": input.frames.length(),
    "sampled_frames": stats.sampled,
    "iou_threshold": 0.5,
    "matched_boxes": stats.matched,
    "missed_boxes": stats.missed,
    "unmatched_detections": stats.extra,
    "empty_region_frames": stats.empty,
    "empty_region_with_detection_frames": stats.empty_with_detection,
    "interruptions": stats.interruptions,
    "with_overlap": stats.with_overlap,
    "possible_foreground": stats.possible_foreground,
    "near_line": stats.near_line,
    "near_line_and_possible_foreground": stats.near_line_foreground,
    "interruption_examples": stats.examples,
    "empty_region_examples": stats.empty_examples,
  }
}
