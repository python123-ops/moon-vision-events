///|
pub fn audit_camera(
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
/// Check that one camera can share ground truth between the two configurations.
pub fn check_camera_pair(
  base : @engine.Bundle,
  candidate : @engine.Bundle,
  id : String,
) -> (@engine.Camera, @engine.Camera) raise @engine.VisionError {
  let camera = audit_camera(base, id)
  let other = audit_camera(candidate, id)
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
  (camera, other)
}

///|
priv struct LineReview {
  mut references : Int64
  mut fp : Int64
  mut fn_count : Int64
  mut outside_limits : Int32
  mut regressions : Int32
  latency : LineLatency?
}

///|
priv struct CameraReview {
  lines : Map[Int32, LineReview]
  regions : Array[Int32]
  filters : Json?
  failed_clips : Map[(String, Int64), Json]
}

///|
priv struct Rollout {
  baseline : String
  candidate : String
  cameras : Map[String, CameraReview]
}

///|
fn Events::line_scores(
  self : Events,
  lines : Map[Int32, LineReview],
) -> Map[Int32, @evaluation.Score] raise {
  let labels = self.matched.map(pair => pair.reference) + self.missing
  let observed = self.matched.map(pair => pair.candidate) + self.added
  guard labels.iter().all(row => lines.contains(row.rule_id)) &&
    observed.iter().all(row => lines.contains(row.rule_id)) else {
    raise @engine.Invalid("audit refers to an unconfigured line")
  }
  let scores = Map([])
  for id in lines.keys() {
    scores[id] = @evaluation.evaluate(
        labels.filter(row => row.rule_id == id),
        observed.filter(row => row.rule_id == id),
      ).score
  }
  scores
}

///|
fn Rollout::record(self : Rollout, audit : Audit, source : Json) -> Unit raise {
  guard self.baseline == audit.baseline_bundle_id &&
    self.candidate == audit.candidate_bundle_id else {
    raise @engine.Invalid("audit does not match the requested bundle pair")
  }
  let area = audit.occupancy
  guard self.cameras.get(area.camera_id) is Some(view) else {
    raise @engine.Invalid("audit refers to an unconfigured camera")
  }
  let regions = area.regions.map(region => region.region_id)
  regions.sort()
  guard regions == view.regions else {
    raise @engine.Invalid("audit does not cover the configured regions")
  }
  guard source is Object(fields) && fields.get("width_filters") == view.filters else {
    raise @engine.Invalid("audit width filters do not match the bundles")
  }
  let before = audit.baseline.line_scores(view.lines)
  let after = audit.candidate.line_scores(view.lines)
  let failing_lines : Map[Int32, Json] = Map([])
  for id, line in view.lines {
    let score = after[id]
    line.references += (score.tp + score.fn_count).to_int64()
    line.fp += score.fp.to_int64()
    line.fn_count += score.fn_count.to_int64()
    let limits = absolute_crossings(score)
    let regression = @evaluation.regression(
      before[id],
      score,
      maximum_loss=MAXIMUM_REGRESSION,
    )
    if !limits {
      line.outside_limits += 1
    }
    if regression {
      line.regressions += 1
    }
    let late = match line.latency {
      None => None
      Some(policy) => {
        guard audit.confirmation_trace is Some(trace) else {
          raise @engine.Invalid(
            "delay checks require audit --with-confirmations",
          )
        }
        policy.review(id, trace)
      }
    }
    if !limits || regression || late is Some(_) {
      let detail : Json = {
        "rule_id": id,
        "absolute_limits_met": limits,
        "regression": regression,
        "baseline": before[id].to_json(),
        "candidate": score.to_json(),
      }
      if late is Some(value) && detail is Object(fields) {
        fields["confirmation_delay_us"] = value
      }
      failing_lines[id] = detail
    }
  }
  if !audit.passed || !failing_lines.is_empty() {
    view.failed_clips[(area.session_id, area.start_us)] = audit.failure_detail(
      failing_lines,
    )
  }
}

///|
/// Report the clip that blocked deployment even if only an individual
/// line failed. A camera-wide score alone can mask a quiet lane.
fn Audit::failure_detail(self : Audit, lines : Map[Int32, Json]) -> Json {
  let area = self.occupancy
  let line_ids = lines.keys().to_array()
  line_ids.sort()
  let failed = area.regions.filter(region => !region.passed)
  failed.sort_by((a, b) => a.region_id.compare(b.region_id))
  let regions : Array[Json] = failed.map(region => {
    let sample = region.candidate
    {
      "region_id": region.region_id,
      "failed_checks": region.failed_checks,
      "unobserved_us": sample.labelled_us - sample.observed_us,
      "false_positive_us": sample.false_positive_us,
      "false_negative_us": sample.false_negative_us,
      "coverage_fraction": sample.coverage_fraction,
      "error_fraction": sample.error_fraction,
      "window_mae": sample.window_mae,
    }
  })
  {
    "session_id": area.session_id,
    "start_us": area.start_us,
    "end_us": area.end_us,
    "recording_fingerprint": area.recording_fingerprint,
    "crossings_passed": self.crossings_passed,
    "occupancy_passed": area.passed,
    "baseline": self.baseline.score,
    "candidate": self.candidate.score,
    "failed_lines": line_ids.map(id => lines[id]),
    "failed_regions": regions,
  }
}

///|
fn CameraReview::report(
  self : CameraReview,
  id : String,
  totals : Totals,
) -> Json {
  let failures : Array[String] = []
  if totals.total == 0 {
    failures.push("missing_audit")
  }
  if totals.crossings_passed < totals.total {
    failures.push("crossing_limits")
  }
  if totals.occupancy_passed < totals.total {
    failures.push("occupancy_limits")
  }
  let ids = self.lines.keys().to_array()
  ids.sort()
  let lines : Array[Json] = []
  for key in ids {
    let line = self.lines[key]
    let issues : Array[String] = []
    if line.references == 0L {
      issues.push("untested_line")
    }
    if line.outside_limits > 0 {
      issues.push("line_limits")
    }
    if line.regressions > 0 {
      issues.push("line_regression")
    }
    if line.latency is Some(policy) && policy.exceeded > 0 {
      issues.push("confirmation_delay")
    }
    for issue in issues {
      if !failures.contains(issue) {
        failures.push(issue)
      }
    }
    let row : Json = {
      "rule_id": key,
      "references": line.references.to_double(),
      "fp": line.fp.to_double(),
      "fn_count": line.fn_count.to_double(),
      "outside_limits": line.outside_limits,
      "regressions": line.regressions,
      "failed_checks": issues,
    }
    if line.latency is Some(policy) && row is Object(fields) {
      fields["confirmation_delay_us"] = {
        "measured_clips": policy.measured,
        "exceeded_clips": policy.exceeded,
        "worst_p95": policy.worst_us
        .map(n => @json.to_json(n))
        .unwrap_or(Json::null()),
      }
    }
    lines.push(row)
  }
  let clips = self.failed_clips.keys().to_array()
  clips.sort()
  {
    "camera_id": id,
    "audits": totals.total,
    "failed_clips": clips.map(key => self.failed_clips[key]),
    "passed": failures.is_empty(),
    "failed_checks": failures,
    "lines": lines,
  }
}

///|
/// Require evidence for every configured camera and counting line. Each clip
/// must pass independently, including lines with no traffic in that clip.
pub fn check_rollout(
  base : @engine.Bundle,
  candidate : @engine.Bundle,
  reports : Array[String],
  max_p95_ms? : Int32,
) -> Json raise {
  if max_p95_ms is Some(limit) && limit <= 0 {
    raise @engine.Invalid("confirmation budget must be positive")
  }
  let base = @engine.parse_bundle(base.to_json().stringify())
  let candidate = @engine.parse_bundle(candidate.to_json().stringify())
  let plan : Rollout = {
    baseline: base.id(),
    candidate: candidate.id(),
    cameras: Map([]),
  }
  guard plan.baseline != plan.candidate &&
    base.cameras.length() == candidate.cameras.length() else {
    raise @engine.Invalid("expected distinct bundles with the same cameras")
  }
  for camera in base.cameras {
    let (_, other) = check_camera_pair(base, candidate, camera.id)
    guard !camera.regions.is_empty() else {
      raise @engine.Invalid("rollout requires a region on every camera")
    }
    let regions = camera.regions.map(region => region.id)
    regions.sort()
    let filters : Json? = if base.schema_version >= 13 ||
      candidate.schema_version >= 13 {
      Some({
        "baseline": camera.width_filter
        .map(rule => rule.to_json())
        .unwrap_or(Json::null()),
        "candidate": other.width_filter
        .map(rule => rule.to_json())
        .unwrap_or(Json::null()),
      })
    } else {
      None
    }
    let lines : Map[Int32, LineReview] = Map([])
    for line in camera.lines {
      lines[line.id] = {
        references: 0L,
        fp: 0L,
        fn_count: 0L,
        outside_limits: 0,
        regressions: 0,
        latency: max_p95_ms.map(ms => {
          limit_us: ms.to_int64() * 1000L,
          worst_us: None,
          measured: 0,
          exceeded: 0,
        }),
      }
    }
    plan.cameras[camera.id] = {
      lines,
      regions,
      filters,
      failed_clips: Map([]),
    }
  }
  let (totals, cameras) = collect_audits(reports, rollout=plan)
  let ids = plan.cameras.keys().to_array()
  ids.sort()
  let results : Array[Json] = []
  let mut ready = 0
  for id in ids {
    let scores = cameras.get(id).map(c => c.totals).unwrap_or(Totals::new())
    let row = plan.cameras[id].report(id, scores)
    if row is { "passed": true, .. } {
      ready += 1
    }
    results.push(row)
  }
  let passed = ready == ids.length()
  let result : Json = {
    "kind": "camera.rollout",
    "schema_version": if max_p95_ms is Some(_) {
      2
    } else {
      1
    },
    "baseline_bundle_id": plan.baseline,
    "candidate_bundle_id": plan.candidate,
    "decision": if passed {
      "ready"
    } else {
      "review"
    },
    "passed": passed,
    "ready_cameras": ready,
    "total_cameras": ids.length(),
    "audits": totals.total,
    "cameras": results,
  }
  if max_p95_ms is Some(ms) && result is Object(fields) {
    fields["max_p95_ms"] = @json.to_json(ms)
  }
  result
}
