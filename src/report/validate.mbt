///|
#derive(FromJson, ToJson)
priv struct EventPair {
  reference : @evaluation.ReferenceEvent
  candidate : @evaluation.ReferenceEvent
  offset_us : Int64
}

///|
#derive(FromJson)
priv struct Events {
  score : Json
  matched : Array[EventPair]
  missing : Array[@evaluation.ReferenceEvent]
  added : Array[@evaluation.ReferenceEvent]
}

///|
#derive(FromJson)
priv struct Duration {
  labelled_us : Int64
  observed_us : Int64
  false_positive_us : Int64
  false_negative_us : Int64
  observed_windows : Int32
  coverage_fraction : Double
  error_fraction : Json
  window_mae : Json
}

///|
#derive(FromJson)
priv struct Region {
  region_id : Int32
  baseline : Duration
  candidate : Duration
  passed : Bool
  failed_checks : Array[String]
}

///|
#derive(FromJson)
priv struct Scope {
  camera_id : String
  session_id : String
  start_us : Int64
  end_us : Int64
  recording_fingerprint : String
  minimum_coverage_fraction : Double
  maximum_error_fraction : Double
  maximum_window_mae : Double
  max_metric_regression : Double
  regions : Array[Region]
  passed : Bool
}

///|
#derive(FromJson)
priv struct Audit {
  kind : String
  schema_version : Int32
  frames : Int32
  data_fingerprint : String
  baseline_bundle_id : String
  candidate_bundle_id : String
  event_tolerance_us : Int32
  minimum_f1 : Double
  maximum_count_wape : Double
  max_metric_regression : Double
  passed : Bool
  negative_control : Bool
  absolute_limits_met : Bool
  crossings_passed : Bool
  overall_regression : Bool
  regressed_scenes : Array[String]
  baseline : Events
  candidate : Events
  occupancy : Scope
  confirmation_trace : Trace?
}

///|
fn digest(value : String) -> Bool {
  value.length() == 64 &&
  value.iter().all(c => ('0' <= c && c <= '9') || ('a' <= c && c <= 'f'))
}

///|
fn optional_ratio(value : Json) -> Double? raise {
  match value {
    Null => None
    Number(number, ..) if 0.0 <= number && number <= 1.0 => Some(number)
    _ => raise @engine.Invalid("expected a fraction or null")
  }
}

///|
fn Duration::checked(
  value : Duration,
  span : Int64,
) -> @evaluation.OccupancyScore raise {
  let {
    observed_us,
    false_positive_us,
    false_negative_us,
    coverage_fraction,
    observed_windows,
    ..
  } = value
  let error_fraction = optional_ratio(value.error_fraction)
  let window_mae = optional_ratio(value.window_mae)
  guard value.labelled_us == span &&
    observed_us >= 0L &&
    observed_us <= span &&
    false_positive_us >= 0L &&
    false_negative_us >= 0L &&
    false_positive_us <= observed_us - false_negative_us &&
    coverage_fraction == observed_us.to_double() / span.to_double() else {
    raise @engine.Invalid("inconsistent occupancy durations")
  }
  if observed_us == 0L {
    guard error_fraction is None && window_mae is None && observed_windows == 0 else {
      raise @engine.Invalid("unobserved region has occupancy metrics")
    }
  } else {
    guard observed_windows > 0 &&
      window_mae is Some(_) &&
      error_fraction ==
      Some(
        (false_positive_us + false_negative_us).to_double() /
        observed_us.to_double(),
      ) else {
      raise @engine.Invalid("inconsistent occupancy error")
    }
  }
  {
    labelled_us: span,
    observed_us,
    false_positive_us,
    false_negative_us,
    coverage_fraction,
    error_fraction,
    observed_windows,
    window_mae,
  }
}

///|
fn Scope::validate(scope : Scope) -> (Bool, Bool) raise {
  guard @engine.identifier(scope.camera_id) &&
    @engine.identifier(scope.session_id) &&
    digest(scope.recording_fingerprint) &&
    scope.start_us >= 0L &&
    scope.end_us > scope.start_us &&
    scope.end_us <= 9_000_000_000_000_000L &&
    scope.minimum_coverage_fraction == MINIMUM_COVERAGE &&
    scope.maximum_error_fraction == MAXIMUM_OCCUPANCY_ERROR &&
    scope.maximum_window_mae == MAXIMUM_WINDOW_MAE &&
    scope.max_metric_regression == MAXIMUM_REGRESSION &&
    scope.regions.length() >= 1 &&
    scope.regions.length() <= 16 else {
    raise @engine.Invalid("invalid recording scope or occupancy limits")
  }
  let ids = Map([])
  let mut baseline_ok = true
  let mut candidate_ok = true
  for region in scope.regions {
    let a = region.baseline.checked(scope.end_us - scope.start_us)
    let b = region.candidate.checked(scope.end_us - scope.start_us)
    guard region.region_id > 0 &&
      !ids.contains(region.region_id) &&
      a.observed_us == b.observed_us &&
      a.observed_windows == b.observed_windows &&
      region.failed_checks == occupancy_failures(a, b) &&
      region.passed == region.failed_checks.is_empty() else {
      raise @engine.Invalid(
        "duplicate region or inconsistent occupancy verdict",
      )
    }
    baseline_ok = baseline_ok && occupancy_failures(a, a).is_empty()
    candidate_ok = candidate_ok && occupancy_failures(b, b).is_empty()
    ids[region.region_id] = ()
  }
  guard scope.passed == scope.regions.iter().all(r => r.passed) else {
    raise @engine.Invalid("inconsistent region totals")
  }
  (baseline_ok, candidate_ok)
}

///|
fn Scope::contains_event(scope : Scope, e : @evaluation.ReferenceEvent) -> Bool {
  e.camera_id == scope.camera_id &&
  e.session_id == scope.session_id &&
  e.rule_id > 0 &&
  (e.direction == "left_to_right" || e.direction == "right_to_left") &&
  e.pts_us >= scope.start_us &&
  e.pts_us <= scope.end_us
}

///|
/// Recompute the count error by direction and line. Opposite errors on
/// different lines must not cancel each other in the batch.
fn Events::checked(
  self : Events,
  scope : Scope,
) -> (@evaluation.EventReport, Array[@evaluation.ReferenceEvent]) raise {
  let truth = self.matched.map(row => row.reference) + self.missing
  let observed = self.matched.map(row => row.candidate) + self.added
  guard truth
    .iter()
    .all(e => scope.contains_event(e) && e.pts_us < scope.end_us) &&
    observed.iter().all(e => scope.contains_event(e)) else {
    raise @engine.Invalid("crossing outside the audit scope")
  }
  let actual = @evaluation.evaluate(truth, observed)
  guard actual.score.to_json() == self.score &&
    @json.to_json(actual.matched) == @json.to_json(self.matched) &&
    @json.to_json(actual.missing) == @json.to_json(self.missing) &&
    @json.to_json(actual.added) == @json.to_json(self.added) else {
    raise @engine.Invalid("crossing score disagrees with events")
  }
  (actual, truth)
}

///|
fn Audit::validate(audit : Audit, source : Json) -> CheckedAudit raise {
  let area = audit.occupancy
  guard audit.kind == "camera.audit" &&
    audit.schema_version == 1 &&
    audit.frames > 0 &&
    digest(audit.data_fingerprint) &&
    digest(audit.baseline_bundle_id) &&
    digest(audit.candidate_bundle_id) &&
    audit.event_tolerance_us == 500_000 &&
    audit.minimum_f1 == MINIMUM_F1 &&
    audit.maximum_count_wape == MAXIMUM_COUNT_WAPE &&
    audit.max_metric_regression == MAXIMUM_REGRESSION else {
    raise @engine.Invalid(
      "expected a camera.audit v1 report with standard limits",
    )
  }
  validate_width(source, audit.frames)
  let areas = area.validate()
  let (before, a) = audit.baseline.checked(area)
  let (after, b) = audit.candidate.checked(area)
  let keys = (rows : Array[@evaluation.ReferenceEvent]) => {
    let sorted = rows.map(row => (row.rule_id, row.direction, row.pts_us))
    sorted.sort()
    sorted
  }
  guard keys(a) == keys(b) && a.is_empty() == audit.negative_control else {
    raise @engine.Invalid("mismatched crossing references or negative control")
  }
  audit.validate_trace(source)
  let limits = absolute_crossings(after.score)
  let regression = @evaluation.regression(
    before.score,
    after.score,
    maximum_loss=MAXIMUM_REGRESSION,
  )
  let expected = if regression {
    ["\{area.camera_id}/\{area.session_id}"]
  } else {
    []
  }
  guard audit.absolute_limits_met == limits &&
    audit.overall_regression == regression &&
    audit.regressed_scenes == expected &&
    audit.crossings_passed == (limits && !regression) &&
    audit.passed == (audit.crossings_passed && area.passed) else {
    raise @engine.Invalid("inconsistent audit verdict")
  }
  checked_audit(areas, source, before, after)
}
