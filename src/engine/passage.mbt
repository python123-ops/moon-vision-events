///|
/// Only observed boxes enter the line geometry. The velocity estimate is used
/// exclusively to associate detections in two consecutive frames.
priv struct PassageSample {
  seq : Int32
  pts_us : Int64
  box : @mbmot.BoundingBox
  class_id : Int32
  score : Double
  cx : Double
  cy : Double
  w : Double
  h : Double
  clipped : Bool
}

///|
priv struct Passage {
  id : Int32
  previous : PassageSample?
  latest : PassageSample
  lines : Array[PassageLine]
}

///|
priv struct PassageLine {
  path : FiniteLineState
  origin : (Bool, PassageSample)?
  pending : Crossing?
  samples : Int32
}

///|
fn PassageSample::new(
  frame : DetectionFrame,
  detection : @mbmot.Detection,
) -> PassageSample {
  let box = detection.bbox()
  let (x, y, w, h) = box.to_cxcywh()
  let width = frame.width.to_double()
  let height = frame.height.to_double()
  {
    seq: frame.seq,
    pts_us: frame.pts_us,
    box,
    class_id: detection.class_id(),
    score: detection.score(),
    cx: x / width,
    cy: y / height,
    w: w / width,
    h: h / height,
    clipped: box.x1() <= 1.0 ||
    box.x2() >= width - 1.0 ||
    box.y1() <= 1.0 ||
    box.y2() >= height - 1.0,
  }
}

///|
fn Passage::prediction(self : Passage, pts_us : Int64) -> (Double, Double) {
  let b = self.latest
  guard self.previous is Some(a) else { return (b.cx, b.cy) }
  let ratio = ((pts_us - b.pts_us).to_double() /
  (b.pts_us - a.pts_us).to_double()).min(2.0)
  (b.cx + (b.cx - a.cx) * ratio, b.cy + (b.cy - a.cy) * ratio)
}

///|
fn PassageSample::cost(
  self : PassageSample,
  next : PassageSample,
  prediction : (Double, Double),
) -> Double? {
  guard self.class_id == next.class_id &&
    self.w <= 2.0 * next.w &&
    next.w <= 2.0 * self.w &&
    self.h <= 2.0 * next.h &&
    next.h <= 2.0 * self.h &&
    (self.cx - next.cx).abs() <= 2.0 * self.w &&
    (self.cy - next.cy).abs() <= 2.0 * self.h else {
    return None
  }
  let (x, y) = prediction
  let dx = 2.0 * (next.cx - x) / (self.w + next.w)
  let dy = 2.0 * (next.cy - y) / (self.h + next.h)
  let distance = dx * dx + dy * dy
  guard distance <= 1.0 else { return None }
  let dw = (next.w - self.w) / (self.w + next.w)
  let dh = (next.h - self.h) / (self.h + next.h)
  Some(distance + dw * dw + dh * dh)
}

///|
/// Assign each observation at most once. The two indices give a total order
/// even when two boxes are indistinguishable.
fn associate_passages(
  paths : Array[Passage],
  observations : Array[PassageSample],
  pts_us : Int64,
) -> Array[(Passage?, PassageSample)] {
  let pairs : Array[(Double, Int32, Int32)] = []
  for i, path in paths {
    let predicted = path.prediction(pts_us)
    for j, sample in observations {
      if path.latest.cost(sample, predicted) is Some(cost) {
        pairs.push((cost, i, j))
      }
    }
  }
  pairs.sort_by((a, b) => a.compare(b))
  let used = Array::make(paths.length(), false)
  let assigned = Array::make(observations.length(), false)
  let matches = []
  for pair in pairs {
    let (_, i, j) = pair
    if !used[i] && !assigned[j] {
      used[i] = true
      assigned[j] = true
      matches.push((Some(paths[i]), observations[j]))
    }
  }
  for j, sample in observations {
    if !assigned[j] && sample.score >= 0.25 {
      matches.push((None, sample))
    }
  }
  matches
}

///|
fn PassageSample::step(
  self : PassageSample,
  next : PassageSample,
) -> (Double, Double) {
  (
    2.0 * (next.cx - self.cx) / (self.w + next.w),
    2.0 * (next.cy - self.cy) / (self.h + next.h),
  )
}

///|
/// Measure aligned motion only when both observed steps advance toward
/// the destination side of the line.
fn LineRule::aligned_motion(
  self : LineRule,
  path : Passage,
  c : PassageSample,
  left : Bool,
) -> Double {
  guard path.previous is Some(a) else { return 0.0 }
  let b = path.latest
  let (u, v) = a.step(b)
  let (p, q) = b.step(c)
  let dx = self.end[0] - self.start[0]
  let dy = self.end[1] - self.start[1]
  let ab = dx * (b.cy - a.cy + (b.h - a.h) * 0.5) - dy * (b.cx - a.cx)
  let bc = dx * (c.cy - b.cy + (c.h - b.h) * 0.5) - dy * (c.cx - b.cx)
  if ab * bc > 0.0 && (bc > 0.0) == left {
    u * p + v * q
  } else {
    0.0
  }
}

///|
fn LineRule::advance_passage(
  self : LineRule,
  index : Int32,
  last : Passage?,
  frame : DetectionFrame,
  sample : PassageSample,
  stable : Int32,
  deadline_us : Int64,
) -> (PassageLine, Crossing?) {
  let point = self.anchor(frame, sample.box)
  let prior = last.map(track => track.lines[index])
  let (path, hit) = self.advance(point, prior.map(state => state.path), 1)
  let dx = self.end[0] - self.start[0]
  let dy = self.end[1] - self.start[1]
  let span = dx.abs() * sample.h + dy.abs() * sample.w
  let left = point.side > 0.0
  let clear = !point.on_line() &&
    point.side.abs() >= span * 0.125 &&
    point.side * point.side > 0.0001 * (dx * dx + dy * dy)
  let fresh : PassageLine = {
    path,
    origin: if clear {
      Some((left, sample))
    } else {
      None
    },
    pending: None,
    samples: 0,
  }
  guard last is Some(track) &&
    prior is Some(state) &&
    state.origin is Some((from_left, start)) else {
    return (fresh, None)
  }
  if point.on_line() {
    return ({ ..state, path, samples: 0, }, None)
  }
  if left == from_left {
    return ({ ..fresh, origin: state.origin, }, None)
  }
  // Two truncated boxes cannot establish a reliable point of contact.
  let pending = if hit is Some(_) && !(sample.clipped && track.latest.clipped) {
    hit
  } else {
    state.pending
  }
  // Include time spent exactly on the line, even on the first exit sample.
  if pending is Some(old) && frame.pts_us - old.pts_us > deadline_us {
    return (fresh, None)
  }
  let samples = state.samples + 1
  let waiting = { ..state, path, pending, samples, }
  if !clear {
    return (waiting, None)
  }
  guard pending is Some(crossing) else { return (fresh, None) }
  if sample.seq - start.seq < 2 || sample.score < 0.25 {
    return (waiting, None)
  }
  // Fast vehicles can leave the field of view before a second exit sample.
  let alignment = self.aligned_motion(track, sample, left)
  let sparse = track.previous is Some(prior_sample) &&
    sample.pts_us - prior_sample.pts_us >= 200_000L
  if samples < stable &&
    !(stable == 2 && sparse && hit is Some(_) && alignment >= 0.16) {
    return (waiting, None)
  }
  // A change of box height alone must not turn a parked car into a crossing.
  // A short track needs stronger evidence perpendicular to the line.
  let (u, v) = start.step(sample)
  let normal = dx * (sample.cy - start.cy) - dy * (sample.cx - start.cx)
  let mean_span = (span + dx.abs() * start.h + dy.abs() * start.w) * 0.5
  let progress = if from_left { -normal } else { normal }
  let traveled = u * u + v * v >= 1.0 && progress >= 0.1 * mean_span
  let short = progress >= 0.6 * mean_span &&
    alignment > 0.0 &&
    track.latest.score >= 0.25
  if !traveled && !short {
    return (waiting, None)
  }
  (fresh, Some(crossing))
}

///|
fn Engine::passage_events(
  self : Engine,
  session : CameraSession,
  lines : Array[LineRule],
  frame : DetectionFrame,
  detections : Array[@mbmot.Detection],
) -> Array[VisionEvent] {
  guard !lines.is_empty() else { return [] }
  let observations = detections.filter_map(detection => {
    let sample = PassageSample::new(frame, detection)
    if sample.score >= 0.1 && sample.w > 0.0 && sample.h > 0.0 {
      Some(sample)
    } else {
      None
    }
  })
  let events = []
  let next = []
  let deadline_us = (self.bundle.max_gap_us *
  self.bundle.stable_frames.to_int64()).max(1_000_000L)
  for pair in associate_passages(session.passages, observations, frame.pts_us) {
    let (last, sample) = pair
    let id = match last {
      Some(p) => p.id
      None => {
        let id = session.next_passage_id
        session.next_passage_id += 1
        id
      }
    }
    let states = []
    for index, line in lines {
      let (state, crossing) = line.advance_passage(
        index,
        last,
        frame,
        sample,
        self.bundle.stable_frames,
        deadline_us,
      )
      states.push(state)
      if crossing is Some(hit) {
        events.push(
          self.line_event(session, frame, line.id, id, sample.box, hit),
        )
      }
    }
    next.push({
      id,
      previous: last.map(p => p.latest),
      latest: sample,
      lines: states,
    })
  }
  // Never use an unmatched path on a later frame, even if the ID reappears.
  session.passages = next
  events
}
