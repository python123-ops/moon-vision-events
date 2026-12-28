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
}

///|
priv struct CameraReview {
  lines : Map[Int32, LineReview]
  regions : Array[Int32]
  filters : Json?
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
  for id, line in view.lines {
    let score = after[id]
    line.references += (score.tp + score.fn_count).to_int64()
    line.fp += score.fp.to_int64()
    line.fn_count += score.fn_count.to_int64()
    if !absolute_crossings(score) {
      line.outside_limits += 1
    }
    if @evaluation.regression(
        before[id],
        score,
        maximum_loss=MAXIMUM_REGRESSION,
      ) {
      line.regressions += 1
    }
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
    for issue in issues {
      if !failures.contains(issue) {
        failures.push(issue)
      }
    }
    lines.push({
      "rule_id": key,
      "references": line.references.to_double(),
      "fp": line.fp.to_double(),
      "fn_count": line.fn_count.to_double(),
      "outside_limits": line.outside_limits,
      "regressions": line.regressions,
      "failed_checks": issues,
    })
  }
  {
    "camera_id": id,
    "audits": totals.total,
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
) -> Json raise {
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
      }
    }
    plan.cameras[camera.id] = { lines, regions, filters, }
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
  {
    "kind": "camera.rollout",
    "schema_version": 1,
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
}
