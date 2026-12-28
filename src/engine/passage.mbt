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
  verify_motion : Bool
  turn_until_us : Int64?
  previous : PassageSample?
  latest : PassageSample
  lines : Array[PassageLine]
}

///|
priv struct PassageLine {
  path : FiniteLineState
  approach : PassageSample?
  first_exit : PassageSample?
  crop_start : PassageSample?
  opening : OpeningExit?
  departure : MeasuredExit?
  clock : DepartureClock
  origin : (Bool, PassageSample)?
  pending : Crossing?
  lateral : PassageSample?
  turn : PassageSample?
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
  radius : Double,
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
  guard distance <= radius * radius else { return None }
  let dw = (next.w - self.w) / (self.w + next.w)
  let dh = (next.h - self.h) / (self.h + next.h)
  Some(distance + dw * dw + dh * dh)
}

///|
/// Assign each observation at most once. Established tracks have priority
/// over weak seeds. The indices break ties between identical boxes.
fn associate_passages(
  paths : Array[Passage],
  observations : Array[PassageSample],
  pts_us : Int64,
  version : Int32,
) -> Array[(Passage?, PassageSample)] {
  let tentative = version >= 6
  let dense = version >= 10 &&
    paths.length() > 0 &&
    pts_us - paths[0].latest.pts_us <= DENSE_STEP_US
  let competing = if dense &&
    paths
    .iter()
    .any(path => path.lines.iter().any(line => line.pending is Some(_))) {
    competing_boxes(observations)
  } else {
    []
  }
  let pairs : Array[(Int32, Double, Int32, Int32)] = []
  for i, path in paths {
    let predicted = path.prediction(pts_us)
    let first = path.previous is None
    let weak = first && path.latest.score < 0.25
    let provisional = version >= 14 &&
      path.verify_motion &&
      path.latest.score < 0.25 &&
      path.previous is Some(seed) &&
      seed.score < 0.25
    let dt = pts_us - path.latest.pts_us
    // With no velocity estimate, the wider search is valid only while
    // eight box lengths per second fits the two-length displacement cap.
    // At lower sampling rates keep the original one-length search.
    let wider_search = tentative && first && dt >= 125_000L && dt <= 250_000L
    let radius = if wider_search { dt.to_double() / 125_000.0 } else { 1.0 }
    for j, sample in observations {
      if path.latest.cost(sample, predicted, radius) is Some(cost) {
        // Weak seeds have last priority. A second weak box stays provisional.
        if weak &&
          !(dense && path.dense_seed(sample, cost)) &&
          !(version >= 14 && dense && path.weak_pair(sample, cost)) &&
          (
            !wider_search ||
            sample.score < 0.25 ||
            path.latest.distance2(sample) < 0.25
          ) {
          continue
        }
        if provisional &&
          (!dense || sample.score < 0.4 || sample.clipped || cost >= 0.0625) {
          continue
        }
        if path.verify_motion && !path.consistent_step(sample, version) {
          continue
        }
        // Only an established crossing awaiting confirmation can prefer a
        // nearby strong observation over a competing partial detection.
        let priority = if !competing.is_empty() &&
          competing[j] &&
          !first &&
          path.latest.score >= 0.25 &&
          cost <= 0.25 &&
          path.lines.iter().any(line => line.pending is Some(_)) {
          cost - 0.125 * sample.score
        } else {
          cost
        }
        pairs.push((if weak || provisional { 1 } else { 0 }, priority, i, j))
      }
    }
  }
  pairs.sort_by((a, b) => a.compare(b))
  let used = Array::make(paths.length(), false)
  let assigned = Array::make(observations.length(), false)
  let matches = []
  for pair in pairs {
    let (_, _, i, j) = pair
    if !used[i] && !assigned[j] {
      used[i] = true
      assigned[j] = true
      matches.push((Some(paths[i]), observations[j]))
    }
  }
  for j, sample in observations {
    if !assigned[j] && (tentative || sample.score >= 0.25) {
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
fn PassageSample::distance2(
  self : PassageSample,
  next : PassageSample,
) -> Double {
  let (u, v) = self.step(next)
  u * u + v * v
}

///|
/// A weak or long initial association needs a second moving step with
/// a similar heading. Two different stationary cars cannot confirm it.
fn Passage::consistent_step(
  self : Passage,
  c : PassageSample,
  version : Int32,
) -> Bool {
  guard self.previous is Some(a) else { return false }
  let (u, v) = a.step(self.latest)
  let (p, q) = self.latest.step(c)
  let dot = u * p + v * q
  let distance = p * p + q * q
  // A slow approach can cover less than a tenth of a box between
  // consecutive frames. The dot product still rejects stops and reversals.
  let minimum = if version >= 10 &&
    a.score < 0.25 &&
    self.latest.pts_us - a.pts_us <= DENSE_STEP_US {
    0.0
  } else {
    0.04
  }
  distance >= minimum &&
  dot > 0.0 &&
  2.0 * dot * dot >= (u * u + v * v) * distance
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
fn Anchor::clear_of_line(
  self : Anchor,
  span : Double,
  dx : Double,
  dy : Double,
) -> Bool {
  !self.on_line() &&
  self.side.abs() >= span * 0.125 &&
  self.side * self.side > 0.0001 * (dx * dx + dy * dy)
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
  version : Int32,
  first_seq : Int32,
) -> (PassageLine, Crossing?) {
  let point = self.anchor(frame, sample.box)
  let prior = last.map(track => track.lines[index])
  let (path, hit) = self.advance(point, prior.map(state => state.path), 1)
  let dx = self.end[0] - self.start[0]
  let dy = self.end[1] - self.start[1]
  let span = dx.abs() * sample.h + dy.abs() * sample.w
  let left = point.side > 0.0
  let clear = point.clear_of_line(span, dx, dy)
  let opening = if version >= 16 &&
    last is Some(track) &&
    prior is Some(state) &&
    (state.opening is Some(_) || track.latest.seq == first_seq) {
    self.opening_exit(state, track, sample, hit, first_seq)
  } else {
    None
  }
  let fresh : PassageLine = {
    path,
    origin: if clear {
      Some((left, sample))
    } else {
      None
    },
    approach: if version >= 12 &&
      clear &&
      sample.score >= 0.5 &&
      !sample.clipped {
      Some(sample)
    } else {
      None
    },
    first_exit: None,
    crop_start: None,
    opening,
    departure: None,
    clock: Near,
    pending: None,
    lateral: None,
    turn: None,
    samples: 0,
  }
  if clear && opening is Some(exit) && exit.confirmed(sample, stable) {
    return ({ ..fresh, opening: None, }, Some(exit.hit))
  }
  guard last is Some(track) &&
    prior is Some(state) &&
    state.origin is Some((from_left, start)) else {
    return (fresh, None)
  }
  let approach = if state.approach is Some(_) && track.strong_step(sample) {
    state.approach
  } else {
    None
  }
  if point.on_line() {
    return (
      {
        ..state,
        path,
        approach,
        first_exit: None,
        crop_start: None,
        opening: None,
        departure: None,
        clock: Original,
        samples: 0,
      },
      None,
    )
  }
  if left == from_left {
    // An unverified crop that returned across the line cannot establish
    // displacement for the next approach.
    if state.lateral is Some(_) {
      return (fresh, None)
    }
    let turn = if state.samples > 0 || state.path.latest.on_line() {
      None
    } else if clear &&
      track.turn_until_us is Some(until) &&
      frame.pts_us <= until {
      self.supported_turn(state, start, track.latest, sample, left)
    } else {
      state.turn
    }
    let seed = if approach is Some(_) { approach } else { fresh.approach }
    return ({ ..fresh, origin: state.origin, approach: seed, turn, }, None)
  }
  if version >= 14 &&
    hit is Some(contact) &&
    self.ambiguous_end(frame, start, track, sample, contact, version) {
    return (fresh, None)
  }
  let (pending, lateral) = match hit {
    Some(_) if !(sample.clipped && track.latest.clipped) => (hit, None)
    Some(crossing) if version >= 7 &&
      self.lateral_contact(frame, track.latest, sample, crossing) =>
      (hit, Some(track.latest))
    _ => (state.pending, state.lateral)
  }
  // Include time spent exactly on the line, even on the first exit sample.
  if pending is Some(old) && frame.pts_us - old.pts_us > deadline_us {
    return (fresh, None)
  }
  let samples = state.samples + 1
  let first_exit = if approach is None {
    None
  } else if samples == 1 {
    Some(sample)
  } else {
    state.first_exit
  }
  let clock = if version >= 14 &&
    approach is Some(seed) &&
    pending is Some(contact) &&
    contact.pts_us - seed.pts_us >= 1_000_000L {
    state.clock.advance(
      state.path.latest,
      point,
      contact,
      dx.abs() * track.latest.h + dy.abs() * track.latest.w,
      span,
    )
  } else {
    Original
  }
  let crop_start = if version >= 15 && pending is Some(contact) {
    self.advance_crop(frame, state.crop_start, track.latest, sample, contact)
  } else {
    None
  }
  let departure = if version >= 17 &&
    self.start[1] == self.end[1] &&
    lateral is None &&
    pending is Some(contact) {
    state.measure_exit(track, sample, start, contact, version)
  } else {
    None
  }
  let waiting = {
    ..state,
    departure,
    crop_start,
    opening: None,
    clock,
    path,
    pending,
    lateral,
    samples,
    approach,
    first_exit,
  }
  if version >= 14 &&
    samples >= stable.max(2) &&
    pending is Some(contact) &&
    (
      self.cropped_exit(frame, start, track, sample, contact) ||
      (
        crop_start is Some(before) &&
        before.seq + 1 < track.latest.seq &&
        self.crop_clearance(frame, start, before, track.latest, sample)
      )
    ) {
    return (fresh, Some(contact))
  }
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
  let sustained = version >= 10 &&
    start.score < 0.25 &&
    track.sustained_exit(
      start,
      sample,
      samples,
      alignment,
      progress,
      mean_span,
      deadline_us,
      paired_motion=version >= 14 &&
        samples == 2 &&
        progress - dx.abs() * (sample.h - start.h).abs() * 0.5 >=
        0.4 * mean_span,
    )
  // Weak evidence before the line requires substantial motion across it.
  // Travel parallel to the line is insufficient even on a long track.
  if version >= 6 &&
    start.score < 0.25 &&
    !sustained &&
    (progress < 0.6 * mean_span || alignment <= 0.0) {
    return (waiting, None)
  }
  // An inferred sideways shift of a cropped box cannot confirm a pass.
  if lateral is Some(before) &&
    (
      samples < 2 ||
      progress < 0.6 * mean_span ||
      track.latest.score < 0.25 ||
      !track.latest.visible_height(frame) ||
      !before.coherent_exit(sample, frame)
    ) {
    return (waiting, None)
  }
  // A partial box moving along the line can grow down across it.
  // With little normal displacement and uncertain evidence, wait until
  // its top centre also advances toward the observed destination.
  if version >= 10 &&
    dx != 0.0 &&
    progress < 0.6 * mean_span &&
    (start.clipped || track.latest.score < 0.25) &&
    sample.score < 0.5 {
    let top = normal - dx * (sample.h - start.h) * 0.5
    if (if from_left { -top } else { top }) <= 0.0 {
      return (waiting, None)
    }
  }
  let traveled = u * u + v * v >= 1.0 && progress >= 0.1 * mean_span
  let short = progress >= 0.6 * mean_span &&
    alignment > 0.0 &&
    track.latest.score >= 0.25
  if !traveled && !short && !sustained {
    if version >= 12 &&
      lateral is None &&
      state.path.latest.clear_of_line(
        dx.abs() * track.latest.h + dy.abs() * track.latest.w,
        dx,
        dy,
      ) &&
      (
        (
          departure is Some(measured) &&
          (
            measured.corroborated(start, sample, alignment) ||
            (
              version >= 18 &&
              clock is Original &&
              measured.steady_exit(start, sample, alignment)
            )
          )
        ) ||
        waiting.slow_departure(sample, crossing, alignment, left, dx, dy) ||
        (
          version >= 14 &&
          waiting.approaching_camera(
            sample,
            crossing,
            dy == 0.0,
            alignment,
            first_seq,
          )
        )
      ) {
      return (fresh, Some(clock.apply(crossing)))
    }
    guard lateral is None &&
      state.turn is Some(turn) &&
      samples >= 2 &&
      !sample.clipped &&
      !track.latest.clipped &&
      alignment > 0.0 &&
      track.latest.score >= 0.25 &&
      sample.seq - turn.seq >= 2 &&
      sample.pts_us - turn.pts_us <= deadline_us else {
      return (waiting, None)
    }
    let offset = dx * (sample.cy - turn.cy) - dy * (sample.cx - turn.cx)
    let across = if from_left { -offset } else { offset }
    if across < 0.3 * (span + dx.abs() * turn.h + dy.abs() * turn.w) {
      return (waiting, None)
    }
  }
  (fresh, Some(clock.apply(crossing)))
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
  let refine = self.bundle.schema_version >= 14
  if refine {
    for index, recent in session.recent_hits {
      if !recent.is_empty() {
        session.recent_hits[index] = recent.filter(entry => {
          frame.seq - entry.sample.seq <= 2 &&
          frame.pts_us - entry.sample.pts_us <= 2L * DENSE_STEP_US
        })
      }
    }
  }
  let deadline_us = (self.bundle.max_gap_us *
  self.bundle.stable_frames.to_int64()).max(1_000_000L)
  let tentative = self.bundle.schema_version >= 6
  for
    pair in associate_passages(
      session.passages,
      observations,
      frame.pts_us,
      self.bundle.schema_version,
    ) {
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
        self.bundle.schema_version,
        session.first_seq,
      )
      states.push(state)
      if crossing is Some(hit) {
        if refine {
          let recent = session.recent_hits[index]
          if recent.iter().any(entry => entry.overlaps(id, hit, sample)) {
            continue
          }
          recent.push({ id, hit, sample, })
        }
        events.push(
          self.line_event(session, frame, line.id, id, sample.box, hit),
        )
      }
    }
    next.push({
      id,
      verify_motion: tentative &&
      last is Some(p) &&
      p.previous is None &&
      (p.latest.score < 0.25 || p.latest.distance2(sample) > 1.0),
      // Only a track present when a segment opens can have a truncated
      // approach due to the cut. Do not accumulate extremes on later tracks.
      turn_until_us: match last {
        Some(p) => p.turn_until_us
        None if self.bundle.schema_version >= 7 &&
          frame.seq == session.first_seq => Some(frame.pts_us + deadline_us)
        _ => None
      },
      previous: last.map(p => p.latest),
      latest: sample,
      lines: states,
    })
  }
  // Never use an unmatched path on a later frame, even if the ID reappears.
  session.passages = next
  events
}
