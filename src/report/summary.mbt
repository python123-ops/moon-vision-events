///|
priv struct Counts {
  mut tp : Int64
  mut fp : Int64
  mut fn_count : Int64
  mut absolute_error : Int64
  mut crossings_absolute : Int32
  mut joint_absolute : Int32
}

///|
fn Counts::new() -> Counts {
  {
    tp: 0,
    fp: 0,
    fn_count: 0,
    absolute_error: 0,
    crossings_absolute: 0,
    joint_absolute: 0,
  }
}

///|
fn Counts::add(
  self : Counts,
  score : @evaluation.Score,
  areas_pass : Bool,
) -> Unit {
  if absolute_crossings(score) {
    self.crossings_absolute += 1
    if areas_pass {
      self.joint_absolute += 1
    }
  }
  self.tp += score.tp.to_int64()
  self.fp += score.fp.to_int64()
  self.fn_count += score.fn_count.to_int64()
  // The native count score is a ratio of integers, with no reference
  // denominator on negative controls. Every prediction there is an error.
  self.absolute_error += match score.count_wape {
    Some(wape) =>
      (wape * (score.tp + score.fn_count).to_double() + 0.5).to_int64()
    None => score.fp.to_int64()
  }
}

///|
fn Counts::report(self : Counts) -> Json {
  let labels = self.tp + self.fn_count
  let f1 = if labels == 0L {
    Json::null()
  } else {
    Json::number(
      2.0 * self.tp.to_double() / (labels + self.tp + self.fp).to_double(),
    )
  }
  let wape = if labels == 0L {
    Json::null()
  } else {
    Json::number(self.absolute_error.to_double() / labels.to_double())
  }
  {
    "tp": self.tp.to_double(),
    "fp": self.fp.to_double(),
    "fn_count": self.fn_count.to_double(),
    "f1": f1,
    "count_wape": wape,
    "crossings_absolute": self.crossings_absolute,
    "joint_absolute": self.joint_absolute,
  }
}

///|
priv struct Totals {
  mut total : Int32
  mut passed_count : Int32
  mut crossings_passed : Int32
  mut occupancy_passed : Int32
  mut negative_controls : Int32
  mut crossing_regressions : Int32
  baseline : Counts
  candidate : Counts
  transitions : Transitions
}

///|
fn Totals::new() -> Totals {
  {
    total: 0,
    passed_count: 0,
    crossings_passed: 0,
    occupancy_passed: 0,
    negative_controls: 0,
    crossing_regressions: 0,
    baseline: Counts::new(),
    candidate: Counts::new(),
    transitions: Transitions::new(),
  }
}

///|
fn Totals::add(self : Totals, row : Audit, checked : CheckedAudit) -> Unit {
  self.total += 1
  if row.passed {
    self.passed_count += 1
  }
  if row.crossings_passed {
    self.crossings_passed += 1
  }
  if row.occupancy.passed {
    self.occupancy_passed += 1
  }
  if row.negative_control {
    self.negative_controls += 1
  }
  if row.overall_regression {
    self.crossing_regressions += 1
  }
  self.baseline.add(checked.before, checked.baseline_areas)
  self.candidate.add(checked.after, checked.candidate_areas)
  self.transitions.add(checked, row.passed)
}

///|
fn Totals::report(self : Totals, fields : Map[String, Json]) -> Json {
  fields["total"] = @json.to_json(self.total)
  fields["passed"] = @json.to_json(self.total == self.passed_count)
  fields["passed_count"] = @json.to_json(self.passed_count)
  fields["crossings_passed"] = @json.to_json(self.crossings_passed)
  fields["occupancy_passed"] = @json.to_json(self.occupancy_passed)
  fields["negative_controls"] = @json.to_json(self.negative_controls)
  fields["crossing_regressions"] = @json.to_json(self.crossing_regressions)
  fields["baseline"] = self.baseline.report()
  fields["candidate"] = self.candidate.report()
  fields["transitions"] = @json.to_json(self.transitions)
  Json::object(fields)
}

///|
priv struct AreaTotals {
  mut passed_count : Int32
  mut observed_us : Int64
  mut labelled_us : Int64
  mut false_positive_us : Int64
  mut false_negative_us : Int64
  failures : Map[String, Int32]
}

///|
fn AreaTotals::report(self : AreaTotals, id : Int32) -> Json {
  let errors = self.false_negative_us + self.false_positive_us
  {
    "region_id": id,
    "passed_count": self.passed_count,
    "labelled_us": self.labelled_us,
    "observed_us": self.observed_us,
    "false_positive_us": self.false_positive_us,
    "false_negative_us": self.false_negative_us,
    "coverage_fraction": self.observed_us.to_double() /
    self.labelled_us.to_double(),
    "error_fraction": if self.observed_us > 0L {
      Json::number(errors.to_double() / self.observed_us.to_double())
    } else {
      Json::null()
    },
    "failed_checks": self.failures,
  }
}

///|
priv struct Camera {
  totals : Totals
  regions : Map[Int32, AreaTotals]
  intervals : Map[String, Array[(Int64, Int64)]]
  baseline : String
  candidate : String
}

///|
fn Camera::record(self : Camera, audit : Audit) -> Unit raise {
  let area = audit.occupancy
  guard self.baseline == audit.baseline_bundle_id &&
    self.candidate == audit.candidate_bundle_id else {
    raise @engine.Invalid("bundle pair changed within one camera")
  }
  let spans = self.intervals.get_or_default(area.session_id, [])
  for pair in spans {
    if pair.0 < area.end_us && pair.1 > area.start_us {
      raise @engine.Invalid(
        "overlapping audits for \{area.camera_id}/\{area.session_id}",
      )
    }
  }
  spans.push((area.start_us, area.end_us))
  self.intervals[area.session_id] = spans
  let first = self.regions.is_empty()
  for r in area.regions {
    if first {
      self.regions[r.region_id] = {
        passed_count: 0,
        observed_us: 0,
        labelled_us: 0,
        false_positive_us: 0,
        false_negative_us: 0,
        failures: Map([]),
      }
    }
    guard self.regions.get(r.region_id) is Some(t) else {
      raise @engine.Invalid("region set changed within one camera")
    }
    t.labelled_us += r.candidate.labelled_us
    t.observed_us += r.candidate.observed_us
    t.false_positive_us += r.candidate.false_positive_us
    t.false_negative_us += r.candidate.false_negative_us
    if r.passed {
      t.passed_count += 1
    }
    for failure in r.failed_checks {
      t.failures[failure] = t.failures.get_or_default(failure, 0) + 1
    }
  }
  guard self.regions.length() == area.regions.length() else {
    raise @engine.Invalid("missing audit region")
  }
}

///|
fn Camera::report(self : Camera, camera_id : String) -> Json {
  let ids = self.regions.keys().to_array()
  ids.sort()
  let regions = ids.map(id => self.regions[id].report(id))
  self.totals.report({
    "camera_id": @json.to_json(camera_id),
    "baseline_bundle_id": @json.to_json(self.baseline),
    "candidate_bundle_id": @json.to_json(self.candidate),
    "regions": @json.to_json(regions),
  })
}

///|
/// Summarize up to 256 native camera.audit JSON documents. Each camera
/// compares one bundle pair over disjoint media intervals per session.
/// Aggregate ratios describe the batch. Every clip must independently pass.
pub fn summarize(reports : Array[String]) -> Json raise {
  let (totals, cameras) = collect_audits(reports)
  let ids = cameras.keys().to_array()
  ids.sort()
  totals.report({
    "kind": Json::string("camera.summary"),
    "schema_version": Json::number(1),
    "cameras": @json.to_json(ids.map(id => cameras[id].report(id))),
  })
}

///|
fn collect_audits(
  reports : Array[String],
  rollout? : Rollout,
) -> (Totals, Map[String, Camera]) raise {
  guard reports.length() >= 1 && reports.length() <= 256 else {
    raise @engine.Invalid("expected 1 to 256 camera audits")
  }
  let totals = Totals::new()
  let cameras : Map[String, Camera] = Map([])
  for index, text in reports {
    try {
      let source = @wire.parse(text, 20)
      let audit : Audit = @json.from_json(source)
      let checked = audit.validate(source)
      let id = audit.occupancy.camera_id
      if !cameras.contains(id) {
        cameras[id] = {
          totals: Totals::new(),
          regions: Map([]),
          intervals: Map([]),
          baseline: audit.baseline_bundle_id,
          candidate: audit.candidate_bundle_id,
        }
      }
      let camera = cameras[id]
      camera.record(audit)
      if rollout is Some(plan) {
        plan.record(audit, source)
      }
      camera.totals.add(audit, checked)
      totals.add(audit, checked)
    } catch {
      @engine.Invalid(message) =>
        raise @engine.Invalid("audit \{index + 1}: \{message}")
      err => raise @engine.Invalid("audit \{index + 1}: \{err}")
    }
  }
  (totals, cameras)
}
