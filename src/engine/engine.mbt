///|
priv struct PreviousFrame {
  session_id : String
  seq : Int32
  pts_us : Int64
  width : Int32
  height : Int32
}

///|
priv struct CameraSession {
  first_seq : Int32
  tracker : @mbmot.Tracker
  spatial : @analytics.SpatialAnalyzer
  mut frames : Int32
  mut counts : Array[(Int32, Int32)]
  mut motion : Map[(Int32, Int32), MotionSample]
  queues : Map[Int32, QueueMemory]
  mut line_evidence : Map[(Int32, Int32), LineEvidence]
  mut finite_lines : Map[(Int32, Int32), CrossingState]
  mut passages : Array[Passage]
  recent_hits : Array[Array[ConfirmedPassage]]
  mut next_passage_id : Int32
}

///|
struct CameraState {
  config : Camera
  mut current : CameraSession?
  mut previous : PreviousFrame?
  mut cursor : (String, Int32)?
}

///|
pub struct Engine {
  bundle : Bundle
  bundle_id : String
  cameras : Map[String, CameraState]
}

///|
pub(all) struct FrameResult {
  events : Array[VisionEvent]
  occupancy : Array[Occupancy]
  gap : CoverageGap?
  width_rejected : Int32
}

///|
pub fn Engine::new(bundle : Bundle) -> Engine raise {
  let bundle = parse_bundle(bundle.to_json().stringify())
  let cameras = Map([])
  for config in bundle.cameras {
    cameras[config.id] = {
      config,
      current: None,
      previous: None,
      cursor: None,
    }
  }
  { bundle, bundle_id: bundle.id(), cameras, }
}

///|
fn Engine::camera(
  self : Engine,
  camera_id : String,
) -> CameraState raise VisionError {
  match self.cameras.get(camera_id) {
    Some(state) => state
    None => raise Invalid("unknown camera \{camera_id}")
  }
}

///|
fn CameraState::cut(self : CameraState, reason : String) -> CoverageGap? {
  self.current = None
  let previous = self.previous
  self.previous = None
  previous.map(p => {
    camera_id: self.config.id,
    session_id: p.session_id,
    reason,
    after_seq: p.seq,
    after_pts_us: p.pts_us,
  })
}

///|
pub fn Engine::interrupt(
  self : Engine,
  gap : Gap,
) -> CoverageGap? raise VisionError {
  let state = self.camera(gap.camera_id)
  match state.previous {
    Some(previous) if previous.session_id == gap.session_id =>
      state.cut(gap.reason)
    _ => None
  }
}

///|
pub fn Engine::reset_camera(
  self : Engine,
  camera_id : String,
) -> Unit raise VisionError {
  let state = self.camera(camera_id)
  ignore(state.cut("reset"))
  state.cursor = None
}

///|
fn discontinuity(
  previous : PreviousFrame,
  incoming : DetectionFrame,
  max_gap_us : Int64,
) -> String? {
  if incoming.session_id != previous.session_id {
    Some("new_session")
  } else if incoming.width != previous.width ||
    incoming.height != previous.height {
    Some("resolution_change")
  } else if incoming.pts_us <= previous.pts_us {
    Some("timestamp_reset")
  } else if incoming.seq != previous.seq + 1 ||
    incoming.pts_us - previous.pts_us > max_gap_us {
    Some("missing_frames")
  } else {
    None
  }
}

///|
fn Bundle::tracker_config(self : Bundle) -> @mbmot.TrackerConfig raise {
  let defaults = @mbmot.TrackerConfig::default()
  if self.schema_version == 1 {
    return defaults
  }
  // Confidence still selects the association pass and qualifies new tracks.
  @mbmot.TrackerConfig::new(
    high_score_threshold=defaults.high_score_threshold(),
    low_score_threshold=defaults.low_score_threshold(),
    new_track_threshold=defaults.new_track_threshold(),
    first_match_max_cost=defaults.first_match_max_cost(),
    second_match_max_cost=defaults.second_match_max_cost(),
    max_lost_frames=defaults.max_lost_frames(),
    min_hits=defaults.min_hits(),
    fuse_score=false,
  )
}

///|
pub fn Engine::apply(
  self : Engine,
  frame : DetectionFrame,
) -> FrameResult raise {
  frame.validate()
  guard frame.model_sha256 == self.bundle.model_sha256 else {
    raise Invalid("frame model does not match active bundle")
  }
  let state = self.camera(frame.camera_id)
  if state.cursor is Some((session_id, seq)) &&
    session_id == frame.session_id &&
    seq >= frame.seq {
    raise Invalid("frame sequence must increase in its session")
  }
  let gap = match state.previous {
    Some(previous) =>
      match discontinuity(previous, frame, self.bundle.max_gap_us) {
        Some(reason) => state.cut(reason)
        None =>
          match state.current {
            Some(session) if session.frames >= 18_000 =>
              state.cut("segment_limit")
            _ => None
          }
      }
    None => None
  }
  let session = match state.current {
    Some(active) => active
    None => {
      let active = {
        first_seq: frame.seq,
        tracker: @mbmot.Tracker::new(self.bundle.tracker_config()),
        spatial: analyzer(
          state.config,
          self.bundle.stable_frames,
          frame.width,
          frame.height,
          include_lines=self.bundle.schema_version == 1,
        ),
        frames: 0,
        counts: [],
        motion: Map([]),
        queues: Map([]),
        line_evidence: Map([]),
        finite_lines: Map([]),
        passages: [],
        recent_hits: state.config.lines.map(_ => []),
        next_passage_id: 1,
      }
      state.current = Some(active)
      active
    }
  }
  let detections : Array[@mbmot.Detection] = []
  let mut width_rejected = 0
  for detection in frame.detections {
    if detection.score >= self.bundle.minimum_score &&
      detection.xyxy is [x1, y1, x2, y2] {
      if state.config.width_filter is Some(filter) &&
        !filter.accepts(frame.width, frame.height, x2 - x1, y2) {
        width_rejected += 1
        continue
      }
      detections.push(
        @mbmot.Detection::new(
          @mbmot.BoundingBox::new(x1, y1, x2, y2),
          detection.score,
          detection.class_id,
        ),
      )
    }
  }
  let tracked = session.tracker.update(frame.seq, detections)
  let spatial = session.spatial.update_mbmot(frame.seq, tracked)
  let tracks = tracked.tracks()
  let events = if self.bundle.schema_version == 1 {
    self.legacy_events(session, state.config.lines, frame, tracks, spatial)
  } else if self.bundle.schema_version >= 5 {
    self.passage_events(session, state.config.lines, frame, detections)
  } else {
    self.finite_events(session, state.config.lines, frame, tracks)
  }
  let interval = session.advance_regions(
    self.bundle,
    state.config.regions,
    frame,
    tracks,
    spatial,
  )
  if self.bundle.schema_version >= 11 {
    session.advance_queues(
      state.config.regions,
      frame,
      detections,
      tracks,
      spatial,
      interval,
      self.bundle.stable_frames.max(2),
    )
  }
  let occupancy = match state.previous {
    Some(previous) =>
      self.occupancy_slices(session, frame, previous.pts_us, interval)
    None => []
  }
  session.frames += 1
  state.cursor = Some((frame.session_id, frame.seq))
  state.previous = Some({
    session_id: frame.session_id,
    seq: frame.seq,
    pts_us: frame.pts_us,
    width: frame.width,
    height: frame.height,
  })
  { events, occupancy, gap, width_rejected, }
}

///|
fn Engine::legacy_events(
  self : Engine,
  session : CameraSession,
  lines : Array[LineRule],
  frame : DetectionFrame,
  tracks : Array[@mbmot.Track],
  spatial : @analytics.AnalyticsFrame,
) -> Array[VisionEvent] {
  let evidence = Map([])
  let tracks_by_id = Map([])
  for track in tracks {
    tracks_by_id[track.track_id()] = track
    for line in lines {
      let key = (line.id, track.track_id())
      evidence[key] = line.observe(
        frame,
        track.bbox(),
        session.line_evidence.get(key),
      )
    }
  }
  session.line_evidence = evidence
  let events : Array[VisionEvent] = []
  for event in spatial.events() {
    if event is LineCrossed(line_id~, track_id~, direction~) {
      let direction = match direction {
        LeftToRight => "left_to_right"
        RightToLeft => "right_to_left"
      }
      match (tracks_by_id.get(track_id), evidence.get((line_id, track_id))) {
        (Some(track), Some({ pending: Some(crossing), .. })) if crossing.direction ==
          direction &&
          frame.seq - crossing.after_seq < self.bundle.stable_frames =>
          events.push(
            self.line_event(
              session,
              frame,
              line_id,
              track_id,
              track.bbox(),
              crossing,
            ),
          )
        _ => ()
      }
    }
  }
  events
}

///|
fn Engine::finite_events(
  self : Engine,
  session : CameraSession,
  lines : Array[LineRule],
  frame : DetectionFrame,
  tracks : Array[@mbmot.Track],
) -> Array[VisionEvent] {
  let evidence = Map([])
  let events = []
  for track in tracks {
    let box = track.bbox()
    for line in lines {
      let key = (line.id, track.track_id())
      let (state, crossing) = line.advance_for_bundle(
        line.anchor(frame, box),
        session.finite_lines.get(key),
        self.bundle,
      )
      evidence[key] = state
      if crossing is Some(hit) {
        events.push(
          self.line_event(session, frame, line.id, track.track_id(), box, hit),
        )
      }
    }
  }
  session.finite_lines = evidence
  events
}

///|
fn Engine::line_event(
  self : Engine,
  session : CameraSession,
  frame : DetectionFrame,
  line_id : Int32,
  track_id : Int32,
  box : @mbmot.BoundingBox,
  crossing : Crossing,
) -> VisionEvent {
  let direction = crossing.direction
  let event_id = sha256_text(
    "\{self.bundle_id}/\{frame.camera_id}/\{frame.session_id}/\{session.first_seq}/\{frame.seq}/\{line_id}/\{track_id}/\{direction}",
  )
  {
    schema_version: 1,
    event_id,
    bundle_id: self.bundle_id,
    model_sha256: frame.model_sha256,
    camera_id: frame.camera_id,
    session_id: frame.session_id,
    segment_first_seq: session.first_seq,
    kind: "line.crossed",
    rule_id: line_id,
    direction,
    pts_us: crossing.pts_us,
    raw_contact_us: crossing.raw_contact_us,
    confirmed_pts_us: frame.pts_us,
    track_id,
    evidence_from_seq: crossing.before_seq,
    evidence_to_seq: frame.seq,
    frame_width: frame.width,
    frame_height: frame.height,
    xyxy: [box.x1(), box.y1(), box.x2(), box.y2()],
  }
}

///|
fn Engine::occupancy_slices(
  self : Engine,
  session : CameraSession,
  frame : DetectionFrame,
  previous_pts : Int64,
  interval : Array[(Int32, Int32)],
) -> Array[Occupancy] {
  let slices = []
  let size = self.bundle.window_us
  let mut start = previous_pts
  while start < frame.pts_us {
    let window = start / size * size
    let stop = (window + size).min(frame.pts_us)
    let duration = stop - start
    for pair in interval {
      let (region, count) = pair
      slices.push({
        bundle_id: self.bundle_id,
        camera_id: frame.camera_id,
        session_id: frame.session_id,
        segment_first_seq: session.first_seq,
        region_id: region,
        window_start_us: window,
        window_us: size,
        observed_us: duration,
        occupied_us: if count > 0 {
          duration
        } else {
          0L
        },
        vehicle_us: duration * count.to_int64(),
        peak: count,
      })
    }
    start = stop
  }
  slices
}
