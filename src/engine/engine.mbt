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
  mut line_evidence : Map[(Int32, Int32), LineEvidence]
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
        tracker: @mbmot.Tracker::new(@mbmot.TrackerConfig::default()),
        spatial: analyzer(
          state.config,
          self.bundle.stable_frames,
          frame.width,
          frame.height,
        ),
        frames: 0,
        counts: [],
        line_evidence: Map([]),
      }
      state.current = Some(active)
      active
    }
  }
  let detections : Array[@mbmot.Detection] = []
  for detection in frame.detections {
    if detection.score >= self.bundle.minimum_score &&
      detection.xyxy is [x1, y1, x2, y2] {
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
  let evidence = Map([])
  let tracks_by_id = Map([])
  for track in tracked.tracks() {
    tracks_by_id[track.track_id()] = track
    for line in state.config.lines {
      let key = (line.id, track.track_id())
      evidence[key] = line.observe(
        frame,
        track.bbox(),
        session.line_evidence.get(key),
      )
    }
  }
  session.line_evidence = evidence
  let occupancy = match state.previous {
    Some(previous) => self.occupancy_slices(session, frame, previous.pts_us)
    None => []
  }
  session.counts = spatial
    .region_counts()
    .map(region => (region.region_id(), region.current_occupancy()))
  session.frames += 1
  state.cursor = Some((frame.session_id, frame.seq))
  state.previous = Some({
    session_id: frame.session_id,
    seq: frame.seq,
    pts_us: frame.pts_us,
    width: frame.width,
    height: frame.height,
  })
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
          frame.seq - crossing.after_seq < self.bundle.stable_frames => {
          let box = track.bbox()
          let event_id = sha256_text(
            "\{self.bundle_id}/\{frame.camera_id}/\{frame.session_id}/\{session.first_seq}/\{frame.seq}/\{line_id}/\{track_id}/\{direction}",
          )
          events.push({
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
            confirmed_pts_us: frame.pts_us,
            track_id,
            evidence_from_seq: crossing.before_seq,
            evidence_to_seq: frame.seq,
            frame_width: frame.width,
            frame_height: frame.height,
            xyxy: [box.x1(), box.y1(), box.x2(), box.y2()],
          })
        }
        _ => ()
      }
    }
  }
  { events, occupancy, gap, }
}

///|
fn Engine::occupancy_slices(
  self : Engine,
  session : CameraSession,
  frame : DetectionFrame,
  previous_pts : Int64,
) -> Array[Occupancy] {
  let slices = []
  let size = self.bundle.window_us
  let mut start = previous_pts
  while start < frame.pts_us {
    let window = start / size * size
    let stop = (window + size).min(frame.pts_us)
    let duration = stop - start
    for pair in session.counts {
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
