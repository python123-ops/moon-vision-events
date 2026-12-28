///|
/// Preserve every other camera and all coordinates, thresholds and timing.
/// A setting chosen for one region must not disable filtering elsewhere.
fn presence_bundle(
  base : @engine.Bundle,
  camera_id : String,
  regions : Array[Int32],
) -> @engine.Bundle raise {
  let camera = @report.audit_camera(base, camera_id)
  let chosen = Map([])
  for id in regions {
    guard !chosen.contains(id) &&
      camera.regions.iter().any(r => r.id == id && r.motion is Some(_)) else {
      raise @engine.Invalid("expected distinct motion-filtered region IDs")
    }
    chosen[id] = ()
  }
  let updated = camera.regions.map(r => {
    if chosen.contains(r.id) {
      { ..r, motion: None, }
    } else {
      r
    }
  })
  let cameras = base.cameras.map(c => {
    if c.id == camera_id {
      { ..c, regions: updated, }
    } else {
      c
    }
  })
  let next = { ..base, cameras, }
  // Validate the exact representation a consumer can extract from the report.
  @engine.parse_bundle(next.to_json().stringify())
}

///|
priv struct ControlRun {
  original : AuditRun
  alternative : AuditRun
  frames : Int32
  gap_count : Int32
}

///|
async fn compare_presence(
  base : @engine.Bundle,
  proposed : @engine.Bundle,
  path : String,
  reference : @evaluation.RegionAudit,
  text : String,
) -> ControlRun {
  let original = AuditRun::new(reference, calibration=true)
  let alternative = AuditRun::new(
    @evaluation.RegionAudit::parse(text, proposed),
  )
  let a = replay(base, path, false, audit_run=original)
  let b = replay(proposed, path, false, audit_run=alternative)
  guard original.recording == alternative.recording &&
    a.fingerprint == b.fingerprint &&
    a.gap_count == b.gap_count &&
    a.confirmation_delays == b.confirmation_delays &&
    ToJson::to_json(a.events) == ToJson::to_json(b.events) else {
    raise @engine.Invalid("calibration changed the input or crossing results")
  }
  { original, alternative, frames: a.frames, gap_count: a.gap_count, }
}

///|
/// Calibration asks a stricter question than the ordinary audit. It requires
/// both states in observed time and a strict reduction in total mistakes.
/// Protect empty periods even when a long queue dominates the recording.
fn selection_failures(
  before : @evaluation.OccupancyScore,
  after : @evaluation.OccupancyScore,
  occupied : Int64,
  empty : Int64,
) -> Array[String] {
  let failed = @report.occupancy_failures(before, after)
  if occupied == 0L {
    failed.push("no_occupied_observations")
  }
  if empty == 0L {
    failed.push("no_empty_observations")
  }
  let new_errors = after.false_positive_us + after.false_negative_us
  if new_errors >= before.false_positive_us + before.false_negative_us {
    failed.push("no_error_reduction")
  }
  let added = after.false_positive_us - before.false_positive_us
  if added.to_double() > @report.MAXIMUM_REGRESSION * empty.to_double() {
    failed.push("empty_time_regression")
  }
  failed
}

///|
/// On the second pass, the set of proposed regions is frozen. Even one
/// failing region vetoes the whole bundle, with no re-selection on that data.
fn ControlRun::review(
  self : ControlRun,
  tested : Array[Int32],
  validation~ : Bool,
  queue~ : Bool = false,
) -> (Array[Int32], Bool, Json) raise {
  let labels = self.original.labels
  let ids = labels.regions.keys().to_array()
  ids.sort()
  let selected = []
  let details : Array[Json] = []
  let mut passed = true
  for id in ids {
    let original = labels.regions[id]
    let alternative = self.alternative.labels.regions[id]
    let before = original.score()
    let after = alternative.score()
    let (occupied, empty) = original.observed_states()
    guard alternative.observed_states() == (occupied, empty) &&
      before.observed_windows == after.observed_windows else {
      raise @engine.Invalid("occupancy observations changed between runs")
    }
    let changed = tested.contains(id)
    let failures = if changed {
      selection_failures(before, after, occupied, empty)
    } else {
      @report.occupancy_failures(before, after)
    }
    if changed &&
      queue &&
      (after.false_negative_us - before.false_negative_us).to_double() >
      @report.MAXIMUM_REGRESSION * occupied.to_double() {
      failures.push("occupied_time_regression")
    }
    let use_presence = changed && failures.is_empty()
    if use_presence {
      selected.push(id)
    }
    // In the first session a rejected change leaves the original in force.
    let retained = !validation && changed && !use_presence
    let meets = if retained {
      @report.occupancy_failures(before, before).is_empty()
    } else {
      failures.is_empty()
    }
    if !meets {
      passed = false
    }
    details.push({
      "region_id": id,
      "tested_presence": changed,
      "observed_occupied_us": occupied,
      "observed_empty_us": empty,
      "baseline": before,
      "comparison": after,
      "failed_checks": failures,
      "passed": meets,
    })
  }
  (
    selected,
    passed,
    {
      "session_id": labels.session_id,
      "recording_fingerprint": self.original.recording,
      "frames": self.frames,
      "gap_count": self.gap_count,
      "passed": passed,
      "regions": details,
    },
  )
}

///|
/// Rebuild the proposed edits on top of the baseline. Only the selected
/// camera's queue settings may differ. A schema upgrade from 10 keeps the
/// same crossing and motion algorithms for other cameras.
fn queue_edits(
  base : @engine.Bundle,
  proposed : @engine.Bundle,
  camera_id : String,
) -> Array[Int32] raise {
  let version = if base.schema_version == 10 { 11 } else { base.schema_version }
  guard version >= 11 && proposed.schema_version == version else {
    raise @engine.Invalid(
      "queue comparison requires matching schemas from v11 or an upgrade from v10 to v11",
    )
  }
  let other = @report.audit_camera(proposed, camera_id)
  let changed = []
  let cameras = base.cameras.map(camera => {
    if camera.id != camera_id {
      return camera
    }
    let regions = camera.regions.map(region => {
      for target in other.regions {
        if target.id == region.id &&
          target.queue is Some(rule) &&
          target.to_json() != region.to_json() {
          changed.push(region.id)
          return { ..region, motion: None, queue: Some(rule), }
        }
      }
      region
    })
    { ..camera, regions, }
  })
  let expected = { ..base, schema_version: version, cameras, }
  guard !changed.is_empty() && proposed.to_json() == expected.to_json() else {
    raise @engine.Invalid(
      "only queue settings on the labelled camera may change",
    )
  }
  changed.sort()
  changed
}

///|
async fn calibrate(
  base : @engine.Bundle,
  training_file : String,
  training_labels : String,
  check_file : String,
  check_labels : String,
  queue? : @engine.Bundle,
) -> Int32 {
  let labels = read_text(training_labels, 8_388_608L)
  let first = @evaluation.RegionAudit::parse(labels, base)
  let camera = @report.audit_camera(base, first.camera_id)
  let fixed = queue is Some(_)
  let ids = match queue {
    Some(proposal) => queue_edits(base, proposal, camera.id)
    None =>
      camera.regions.filter_map(r => {
        if r.motion is Some(_) {
          Some(r.id)
        } else {
          None
        }
      })
  }
  guard !ids.is_empty() else {
    raise @engine.Invalid("no motion filters on the labelled camera")
  }
  let trial = compare_presence(
    base,
    match queue {
      Some(proposal) => proposal
      None => presence_bundle(base, camera.id, ids)
    },
    training_file,
    first,
    labels,
  )
  let (fitted_ids, fitted, training) = trial.review(
    ids,
    validation=fixed,
    queue=fixed,
  )
  // A supplied proposal is indivisible. Test it unchanged on both sessions.
  let selected = if fixed { ids } else { fitted_ids }
  let proposal = match queue {
    Some(candidate) => candidate
    None => presence_bundle(base, camera.id, selected)
  }
  let holdout = read_text(check_labels, 8_388_608L)
  let second = @evaluation.RegionAudit::parse(holdout, base)
  guard first.camera_id == second.camera_id &&
    first.session_id != second.session_id else {
    raise @engine.Invalid("use two sessions of the same camera for calibration")
  }
  let check = compare_presence(base, proposal, check_file, second, holdout)
  guard trial.original.detections != check.original.detections else {
    raise @engine.Invalid("validation repeats the calibration detections")
  }
  let (_, verified, validation) = check.review(
    selected,
    validation=true,
    queue=fixed,
  )
  let passed = fitted && verified
  let eligible = passed && !selected.is_empty()
  let decision = if !passed {
    "review"
  } else if eligible {
    "candidate"
  } else {
    "keep"
  }
  write_line({
    "kind": if fixed {
      "camera.queue_check"
    } else {
      "camera.calibration"
    },
    "schema_version": 1,
    "camera_id": camera.id,
    "baseline_bundle_id": base.id(),
    "tested_bundle_id": proposal.id(),
    "selected_regions": selected,
    "training": training,
    "validation": validation,
    "passed": passed,
    "decision": decision,
    "candidate": if eligible {
      proposal.to_json()
    } else {
      Json::null()
    },
  })
  if passed {
    0
  } else {
    3
  }
}
