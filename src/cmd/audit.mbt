///|
/// Each side sees the exact same detector rows, including confidence and
/// coordinates. The ordinary compare fingerprint covers only the timeline.
priv struct AuditRun {
  labels : @evaluation.RegionAudit
  mut last_pts : Int64?
  mut recording : String
}

///|
fn AuditRun::new(labels : @evaluation.RegionAudit) -> AuditRun {
  { labels, last_pts: None, recording: "", }
}

///|
fn AuditRun::record(
  self : AuditRun,
  row : String,
  camera : String,
  session : String,
) -> Unit raise @engine.VisionError {
  guard camera == self.labels.camera_id && session == self.labels.session_id else {
    raise @engine.Invalid(
      "recording does not match the audited camera and session",
    )
  }
  self.recording = @engine.sha256_text("\{self.recording}\n\{row}")
}

///|
fn AuditRun::observe(
  self : AuditRun,
  frame : @engine.DetectionFrame,
  slices : Array[@engine.Occupancy],
) -> Unit raise @engine.VisionError {
  guard self.labels.start_us <= frame.pts_us &&
    frame.pts_us <= self.labels.end_us else {
    raise @engine.Invalid("audit labels must cover the recording")
  }
  if self.last_pts is Some(last) && frame.pts_us <= last {
    raise @engine.Invalid("audit requires increasing media timestamps")
  }
  self.last_pts = Some(frame.pts_us)
  for slice in slices {
    guard self.labels.regions.get(slice.region_id) is Some(evaluator) else {
      raise @engine.Invalid("unlabelled audit region")
    }
    evaluator.observe(slice, frame.pts_us)
  }
}

///|
fn audit_camera(
  bundle : @engine.Bundle,
  id : String,
) -> @engine.Camera raise @engine.VisionError {
  for camera in bundle.cameras {
    if camera.id == id {
      return camera
    }
  }
  raise @engine.Invalid("unknown audit camera")
}

///|
fn check_audit_config(
  base : @engine.Bundle,
  candidate : @engine.Bundle,
  labels : @evaluation.RegionAudit,
  truth : Array[@evaluation.ReferenceEvent],
) -> Unit raise @engine.VisionError {
  let camera = audit_camera(base, labels.camera_id)
  let other = audit_camera(candidate, labels.camera_id)
  guard !camera.lines.is_empty() else {
    raise @engine.Invalid("camera audit requires at least one counting line")
  }
  guard base.model_sha256 == candidate.model_sha256 &&
    base.window_us == candidate.window_us &&
    base.max_gap_us == candidate.max_gap_us &&
    camera.lines.length() == other.lines.length() &&
    camera.regions.length() == other.regions.length() &&
    camera.lines
    .iter()
    .all(line => {
      other.lines
      .iter()
      .any(next => {
        line.id == next.id && line.start == next.start && line.end == next.end
      })
    }) &&
    camera.regions
    .iter()
    .all(region => {
      other.regions
      .iter()
      .any(next => region.id == next.id && region.vertices == next.vertices)
    }) else {
    raise @engine.Invalid(
      "audit requires matching models, geometry, gap limits and windows",
    )
  }
  for event in truth {
    guard event.camera_id == labels.camera_id &&
      event.session_id == labels.session_id &&
      event.pts_us >= labels.start_us &&
      event.pts_us < labels.end_us &&
      camera.lines.iter().any(line => line.id == event.rule_id) else {
      raise @engine.Invalid("crossing reference outside the audit scope")
    }
  }
}

///|
const MINIMUM_COVERAGE = 0.99

///|
const MAXIMUM_OCCUPANCY_ERROR = 0.10

///|
const MAXIMUM_WINDOW_MAE = 0.10

///|
const MAXIMUM_REGRESSION = 0.02

///|
/// An improvement in false positives must not mask a large increase in
/// missed occupancy. Both rates use the same observed time denominator.
fn occupancy_failures(
  before : @evaluation.OccupancyScore,
  after : @evaluation.OccupancyScore,
) -> Array[String] {
  let failed = []
  if after.coverage_fraction < MINIMUM_COVERAGE {
    failed.push("coverage_fraction")
  }
  if !(after.error_fraction is Some(err) && err <= MAXIMUM_OCCUPANCY_ERROR) {
    failed.push("error_fraction")
  }
  if !(after.window_mae is Some(mae) && mae <= MAXIMUM_WINDOW_MAE) {
    failed.push("window_mae")
  }
  if before.error_fraction is Some(a) &&
    after.error_fraction is Some(b) &&
    b > a + MAXIMUM_REGRESSION {
    failed.push("error_regression")
  }
  if before.window_mae is Some(a) &&
    after.window_mae is Some(b) &&
    b > a + MAXIMUM_REGRESSION {
    failed.push("mae_regression")
  }
  let increase = after.false_negative_us - before.false_negative_us
  if increase.to_double() > MAXIMUM_REGRESSION * after.observed_us.to_double() {
    failed.push("missed_time_regression")
  }
  failed
}

///|
fn region_verdict(
  base : AuditRun,
  candidate : AuditRun,
) -> (Bool, Json) raise @engine.VisionError {
  guard base.recording == candidate.recording else {
    raise @engine.Invalid("detection rows changed between audit passes")
  }
  let labels = base.labels
  let ids = labels.regions.keys().to_array()
  ids.sort()
  let mut passed = true
  let regions : Array[Json] = []
  for id in ids {
    let left = labels.regions[id]
    let right = candidate.labels.regions[id]
    let before = left.score()
    let after = right.score()
    guard before.observed_us == after.observed_us &&
      before.observed_windows == after.observed_windows else {
      raise @engine.Invalid("candidate changed the observation timeline")
    }
    let failures = occupancy_failures(before, after)
    if !failures.is_empty() {
      passed = false
    }
    regions.push({
      "region_id": id,
      "baseline": left.report(),
      "candidate": right.report(),
      "failed_checks": failures,
      "passed": failures.is_empty(),
    })
  }
  (
    passed,
    {
      "camera_id": labels.camera_id,
      "session_id": labels.session_id,
      "start_us": labels.start_us,
      "end_us": labels.end_us,
      "recording_fingerprint": base.recording,
      "minimum_coverage_fraction": MINIMUM_COVERAGE,
      "maximum_error_fraction": MAXIMUM_OCCUPANCY_ERROR,
      "maximum_window_mae": MAXIMUM_WINDOW_MAE,
      "max_metric_regression": MAXIMUM_REGRESSION,
      "regions": regions,
      "passed": passed,
    },
  )
}

///|
async fn audit(
  base : @engine.Bundle,
  candidate : @engine.Bundle,
  path : String,
  references : String,
  occupancy_path : String,
) -> Int32 {
  let labels = read_text(occupancy_path, 8_388_608L)
  let first = AuditRun::new(@evaluation.RegionAudit::parse(labels, base))
  let second = AuditRun::new(@evaluation.RegionAudit::parse(labels, candidate))
  // A missing file or a mistakenly empty JSON array cannot be a negative test.
  let negative = references == "--no-crossings"
  let truth = if negative {
    []
  } else {
    @evaluation.parse_reference(read_text(references, 8_388_608L))
  }
  check_audit_config(base, candidate, first.labels, truth)
  let a = replay(base, path, false, review=true, audit_run=first)
  let b = replay(candidate, path, false, review=true, audit_run=second)
  write_comparison(
    base,
    candidate,
    a,
    b,
    truth,
    negative~,
    regions=region_verdict(first, second),
  )
}
