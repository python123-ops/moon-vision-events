///|
#derive(FromJson)
priv struct OccupancyLabel {
  camera_id : String
  session_id : String
  region_id : Int32
  start_us : Int64
  end_us : Int64
  occupied : Bool
}

///|
priv struct LabelTrack {
  labels : Array[OccupancyLabel]
  mut index : Int32
  mut last_end : Int64
  coverage : CoverageLog?
  mut window_start : Int64
  mut window_observed : Int64
  mut window_fp : Int64
  mut window_fn : Int64
}

///|
#derive(ToJson)
priv struct OccupancyErrorWindow {
  camera_id : String
  session_id : String
  region_id : Int32
  window_start_us : Int64
  window_us : Int64
  observed_us : Int64
  false_positive_us : Int64
  false_negative_us : Int64
}

///|
priv struct OccupancyErrors {
  positive : Array[OccupancyErrorWindow]
  negative : Array[OccupancyErrorWindow]
}

///|
/// Rank by lost media time. Resolve ties by time and then by stream.
fn keep_largest(
  windows : Array[OccupancyErrorWindow],
  window : OccupancyErrorWindow,
  duration : (OccupancyErrorWindow) -> Int64,
) -> Unit {
  guard duration(window) > 0L else { return }
  fn rank(w : OccupancyErrorWindow) {
    (-duration(w), w.window_start_us, w.camera_id, w.session_id, w.region_id)
  }
  windows.push(window)
  windows.sort_by((a, b) => rank(a).compare(rank(b)))
  if windows.length() > 5 {
    ignore(windows.pop())
  }
}

///|
fn OccupancyErrors::record(
  self : OccupancyErrors,
  track : LabelTrack,
  window_us : Int64,
) -> Unit {
  guard track.window_fp > 0L || track.window_fn > 0L else { return }
  let label = track.labels[0]
  let window : OccupancyErrorWindow = {
    camera_id: label.camera_id,
    session_id: label.session_id,
    region_id: label.region_id,
    window_start_us: track.window_start,
    window_us,
    observed_us: track.window_observed,
    false_positive_us: track.window_fp,
    false_negative_us: track.window_fn,
  }
  keep_largest(self.positive, window, w => w.false_positive_us)
  keep_largest(self.negative, window, w => w.false_negative_us)
}

///|
/// Accumulate only the portions of engine observations covered by reference labels.
struct OccupancyEvaluator {
  tracks : Map[(String, String, Int32), LabelTrack]
  window_us : Int64
  labelled_us : Int64
  mut observed_us : Int64
  mut observed_occupied_label_us : Int64
  mut false_positive_us : Int64
  mut false_negative_us : Int64
  errors : OccupancyErrors
  mut completed_windows : Int32
  mut window_error_sum : Double
}

///|
pub(all) struct OccupancyScore {
  labelled_us : Int64
  observed_us : Int64
  false_positive_us : Int64
  false_negative_us : Int64
  coverage_fraction : Double
  error_fraction : Double?
  observed_windows : Int32
  window_mae : Double?
}

///|
pub impl ToJson for OccupancyScore with fn to_json(self) -> Json {
  {
    "labelled_us": self.labelled_us,
    "observed_us": self.observed_us,
    "false_positive_us": self.false_positive_us,
    "false_negative_us": self.false_negative_us,
    "coverage_fraction": self.coverage_fraction,
    "error_fraction": self.error_fraction
    .map(value => Json::number(value))
    .unwrap_or(Json::null()),
    "observed_windows": self.observed_windows,
    "window_mae": self.window_mae
    .map(value => Json::number(value))
    .unwrap_or(Json::null()),
  }
}

///|
pub extend OccupancyScore with ToJson::{to_json}

///|
/// Labels are half-open intervals in media time, ordered within each region and session.
pub fn OccupancyEvaluator::parse(
  text : String,
  bundle : @engine.Bundle,
) -> OccupancyEvaluator raise {
  guard bundle.window_us > 0L else {
    raise @engine.Invalid("occupancy window must be positive")
  }
  guard @wire.parse(text, 8) is Array(items) && !items.is_empty() else {
    raise @engine.Invalid("occupancy labels must be a nonempty JSON array")
  }
  let regions = Map([])
  for camera in bundle.cameras {
    for region in camera.regions {
      regions[(camera.id, region.id)] = ()
    }
  }
  let tracks : Map[(String, String, Int32), LabelTrack] = Map([])
  let mut labelled_us = 0L
  for item in items {
    let label : OccupancyLabel = @json.from_json(
      @engine.decode_int64_fields(item, ["start_us", "end_us"]),
    )
    guard regions.contains((label.camera_id, label.region_id)) &&
      @engine.identifier(label.session_id) &&
      label.start_us >= 0L &&
      label.start_us < label.end_us &&
      label.end_us <= 9_000_000_000_000_000L else {
      raise @engine.Invalid("invalid occupancy label or unknown region")
    }
    let duration = label.end_us - label.start_us
    guard labelled_us <= @int64.MAX_VALUE - duration else {
      raise @engine.Invalid("total occupancy label duration exceeds Int64")
    }
    labelled_us += duration
    let key = (label.camera_id, label.session_id, label.region_id)
    match tracks.get(key) {
      Some(track) => {
        guard track.labels[track.labels.length() - 1].end_us <= label.start_us else {
          raise @engine.Invalid("overlapping or unordered occupancy labels")
        }
        track.labels.push(label)
      }
      None =>
        tracks[key] = {
          labels: [label],
          index: 0,
          last_end: 0L,
          coverage: None,
          window_start: 0L,
          window_observed: 0L,
          window_fp: 0L,
          window_fn: 0L,
        }
    }
  }
  {
    tracks,
    window_us: bundle.window_us,
    labelled_us,
    observed_us: 0L,
    observed_occupied_label_us: 0L,
    false_positive_us: 0L,
    false_negative_us: 0L,
    errors: { positive: [], negative: [], },
    completed_windows: 0,
    window_error_sum: 0.0,
  }
}

///|
fn LabelTrack::absolute_error(self : LabelTrack) -> Double {
  (self.window_fp - self.window_fn).abs().to_double() /
  self.window_observed.to_double()
}

///|
/// Each slice ends at the arriving frame or at the window boundary it crossed.
pub fn OccupancyEvaluator::observe(
  self : OccupancyEvaluator,
  slice : @engine.Occupancy,
  frame_pts_us : Int64,
) -> Unit raise @engine.VisionError {
  let key = (slice.camera_id, slice.session_id, slice.region_id)
  guard self.tracks.get(key) is Some(track) else { return }
  let end = frame_pts_us.min(slice.window_start_us + slice.window_us)
  let start = end - slice.observed_us
  guard slice.window_us == self.window_us &&
    slice.window_start_us >= 0L &&
    slice.window_start_us % self.window_us == 0L &&
    slice.observed_us > 0L &&
    start >= slice.window_start_us &&
    start >= track.last_end &&
    (slice.occupied_us == 0L || slice.occupied_us == slice.observed_us) else {
    raise @engine.Invalid("invalid or overlapping occupancy observation")
  }
  track.last_end = end
  if track.coverage is Some(log) {
    log.observe(start, end)
  }
  if track.window_start != slice.window_start_us {
    if track.window_observed > 0L {
      self.errors.record(track, self.window_us)
      self.completed_windows += 1
      self.window_error_sum += track.absolute_error()
    }
    track.window_start = slice.window_start_us
    track.window_observed = 0L
    track.window_fp = 0L
    track.window_fn = 0L
  }
  while track.index < track.labels.length() {
    let label = track.labels[track.index]
    if label.start_us >= end {
      break
    }
    let overlap = label.end_us.min(end) - label.start_us.max(start)
    if overlap > 0L {
      track.window_observed += overlap
      self.observed_us += overlap
      if label.occupied {
        self.observed_occupied_label_us += overlap
      }
      if label.occupied && slice.occupied_us == 0L {
        self.false_negative_us += overlap
        track.window_fn += overlap
      } else if !label.occupied && slice.occupied_us > 0L {
        self.false_positive_us += overlap
        track.window_fp += overlap
      }
    }
    if label.end_us > end {
      break
    }
    track.index += 1
  }
}

///|
/// Return observed reference time (occupied, empty) in microseconds.
/// Gaps in the detector timeline supply no evidence for either state.
pub fn OccupancyEvaluator::observed_states(
  self : OccupancyEvaluator,
) -> (Int64, Int64) {
  (
    self.observed_occupied_label_us,
    self.observed_us - self.observed_occupied_label_us,
  )
}

///|
pub fn OccupancyEvaluator::score(self : OccupancyEvaluator) -> OccupancyScore {
  let mut windows = self.completed_windows
  let mut error_sum = self.window_error_sum
  for track in self.tracks.values() {
    if track.window_observed > 0L {
      windows += 1
      error_sum += track.absolute_error()
    }
  }
  {
    labelled_us: self.labelled_us,
    observed_us: self.observed_us,
    false_positive_us: self.false_positive_us,
    false_negative_us: self.false_negative_us,
    coverage_fraction: self.observed_us.to_double() /
    self.labelled_us.to_double(),
    error_fraction: if self.observed_us == 0L {
      None
    } else {
      Some(
        (self.false_positive_us + self.false_negative_us).to_double() /
        self.observed_us.to_double(),
      )
    },
    observed_windows: windows,
    window_mae: if windows == 0 {
      None
    } else {
      Some(error_sum / windows.to_double())
    },
  }
}

///|
/// Include the five longest errors of each kind, even when they cancel in MAE.
/// A snapshot leaves partially observed windows open for subsequent frames.
pub fn OccupancyEvaluator::report(self : OccupancyEvaluator) -> Json {
  let errors : OccupancyErrors = {
    positive: self.errors.positive.copy(),
    negative: self.errors.negative.copy(),
  }
  for track in self.tracks.values() {
    errors.record(track, self.window_us)
  }
  let result = self.score().to_json()
  if result is Object(fields) {
    fields["worst_false_positive_windows"] = ToJson::to_json(errors.positive)
    fields["worst_false_negative_windows"] = ToJson::to_json(errors.negative)
  }
  result
}
