///|
priv struct LineReader {
  input : &@io.Reader
  mut chunk : Bytes
  mut offset : Int32
}

///|
fn LineReader::new(input : &@io.Reader) -> LineReader {
  { input, chunk: b"", offset: 0, }
}

///|
async fn LineReader::next(self : LineReader) -> String? {
  let row : Array[Byte] = []
  for ;; {
    if self.offset == self.chunk.length() {
      match self.input.read_some(max_len=16_384) {
        None =>
          return if row.is_empty() {
            None
          } else {
            Some(@utf8.decode(Bytes::from_array(row)[:]))
          }
        Some(chunk) => {
          self.chunk = chunk
          self.offset = 0
        }
      }
    }
    let value = self.chunk[self.offset]
    self.offset += 1
    if value == b'\n' {
      return Some(@utf8.decode(Bytes::from_array(row)[:]))
    }
    guard row.length() < 32_768 else {
      raise @engine.Invalid("NDJSON line exceeds 32768 bytes")
    }
    row.push(value)
  }
}

///|
priv struct ReplaySummary {
  fingerprint : String
  frames : Int32
  gap_count : Int32
  width_rejected : Int64
  events : Array[@evaluation.ReferenceEvent]
  confirmation_delays : Array[Int64]
  evidence : EvidenceIndex
}

///|
async fn replay_reader(
  runtime : @engine.Engine,
  input : &@io.Reader,
  emit : Bool,
  occupancy : @evaluation.OccupancyEvaluator?,
  review : Bool,
  audit_run : AuditRun?,
  collect_events : Bool,
) -> ReplaySummary {
  let lines = LineReader::new(input)
  let mut fingerprint = ""
  let mut rows = 0
  let mut frames = 0
  let mut gaps = 0
  let mut width_rejected = 0L
  let events = []
  let confirmation_delays = []
  let evidence : EvidenceIndex = { by_time: Map([]), }
  while lines.next() is Some(line) {
    rows += 1
    if line.trim().is_empty() {
      continue
    }
    try {
      match @engine.parse_input(line) {
        Frame(frame) => {
          let result = runtime.apply(frame)
          width_rejected += result.width_rejected.to_int64()
          frames += 1
          if audit_run is Some(run) {
            run.record(line, frame.camera_id, frame.session_id)
            run.observe(frame, result.occupancy)
          }
          if occupancy is Some(evaluator) {
            for slice in result.occupancy {
              evaluator.observe(slice, frame.pts_us)
            }
          }
          if emit {
            for event in result.events {
              write_line(ToJson::to_json(event))
            }
            for occupancy in result.occupancy {
              write_line({ "kind": "occupancy", "data": occupancy })
            }
          } else if collect_events {
            fingerprint = @engine.sha256_text(
              "\{fingerprint}/frame/\{frame.camera_id}/\{frame.session_id}/\{frame.seq}/\{frame.pts_us}/\{frame.width}/\{frame.height}",
            )
            for event in result.events {
              guard events.length() < 50_000 else {
                raise @engine.Invalid("comparison exceeds 50000 events")
              }
              let observed = @evaluation.of_event(event)
              events.push(observed)
              if review {
                evidence.record(observed, {
                  event_id: event.event_id,
                  track_id: event.track_id,
                  segment_first_seq: event.segment_first_seq,
                  raw_contact_us: event.raw_contact_us,
                  evidence_from_seq: event.evidence_from_seq,
                  evidence_to_seq: event.evidence_to_seq,
                  confirmation_xyxy: event.xyxy,
                })
              }
              confirmation_delays.push(event.confirmed_pts_us - event.pts_us)
            }
          }
          if result.gap is Some(gap) {
            gaps += 1
            if emit {
              write_line({ "kind": "gap", "data": gap })
            }
          }
        }
        Discontinuity(gap) => {
          if audit_run is Some(run) {
            run.record(line, gap.camera_id, gap.session_id)
          }
          if !emit && collect_events {
            fingerprint = @engine.sha256_text(
              "\{fingerprint}/gap/\{gap.camera_id}/\{gap.session_id}/\{gap.reason}",
            )
          }
          if runtime.interrupt(gap) is Some(record) {
            gaps += 1
            if emit {
              write_line({ "kind": "gap", "data": record })
            }
          }
        }
      }
    } catch {
      error => raise @engine.Invalid("NDJSON line \{rows}: \{error}")
    }
  }
  guard frames > 0 else { raise @engine.Invalid("no frames in input") }
  {
    fingerprint,
    frames,
    gap_count: gaps,
    width_rejected,
    events,
    confirmation_delays,
    evidence,
  }
}

///|
/// The order here is emission order. Percentiles sort a separate copy.
fn ReplaySummary::confirmation_trace(run : ReplaySummary) -> Array[Json] {
  run.events.mapi((i, e) => {
    "rule_id": e.rule_id,
    "direction": e.direction,
    "pts_us": e.pts_us,
    "confirmed_pts_us": e.pts_us + run.confirmation_delays[i],
  })
}

///|
async fn replay(
  bundle : @engine.Bundle,
  path : String,
  emit : Bool,
  occupancy? : @evaluation.OccupancyEvaluator,
  review~ : Bool = false,
  audit_run? : AuditRun,
  collect_events~ : Bool = true,
) -> ReplaySummary {
  let runtime = @engine.Engine::new(bundle)
  if path == "-" {
    replay_reader(
      runtime, @stdio.stdin, emit, occupancy, review, audit_run, collect_events,
    )
  } else {
    let file = @fs.open(path, mode=ReadOnly)
    defer file.close()
    replay_reader(
      runtime, file, emit, occupancy, review, audit_run, collect_events,
    )
  }
}

///|
fn meets_crossing_limits(score : @evaluation.Score) -> Bool {
  score.f1 >= @report.MINIMUM_F1 &&
  score.count_wape is Some(wape) &&
  wape <= @report.MAXIMUM_COUNT_WAPE
}

///|
async fn score(
  bundle : @engine.Bundle,
  path : String,
  truth_path : String,
  occupancy_path : String?,
) -> Int32 {
  let truth = @evaluation.parse_reference(read_text(truth_path, 8_388_608L))
  let occupancy = match occupancy_path {
    Some(file) =>
      Some(
        @evaluation.OccupancyEvaluator::parse(
          read_text(file, 8_388_608L),
          bundle,
        ),
      )
    None => None
  }
  let run = replay(bundle, path, false, occupancy?)
  let crossings = @evaluation.evaluate(truth, run.events)
  let occupancy_score : Json = match occupancy {
    Some(evaluator) => evaluator.report()
    None => Json::null()
  }
  let passed = meets_crossing_limits(crossings.score)
  let summary : Json = {
    "schema_version": 1,
    "bundle_id": bundle.id(),
    "data_fingerprint": run.fingerprint,
    "frames": run.frames,
    "gap_count": run.gap_count,
    "event_tolerance_us": 500_000,
    "minimum_f1": @report.MINIMUM_F1,
    "maximum_count_wape": @report.MAXIMUM_COUNT_WAPE,
    "crossing_limits_met": passed,
    "crossings": crossings,
    "confirmation_delay_us": @report.confirmation_delay_summary(
      run.confirmation_delays,
    ),
    "occupancy": occupancy_score,
  }
  if bundle.schema_version >= 13 && summary is Object(fields) {
    fields["width_rejected"] = @json.to_json(run.width_rejected)
  }
  write_line(summary)
  if passed {
    0
  } else {
    3
  }
}

///|
async fn compare(
  base_bundle : @engine.Bundle,
  next_bundle : @engine.Bundle,
  base_path : String,
  next_path : String,
  truth_path : String,
) -> Int32 {
  let truth = @evaluation.parse_reference(read_text(truth_path, 8_388_608L))
  let base = replay(base_bundle, base_path, false, review=true)
  let candidate = replay(next_bundle, next_path, false, review=true)
  write_comparison(base_bundle, next_bundle, base, candidate, truth)
}

///|
async fn write_comparison(
  base_bundle : @engine.Bundle,
  next_bundle : @engine.Bundle,
  base : ReplaySummary,
  candidate : ReplaySummary,
  truth : Array[@evaluation.ReferenceEvent],
  negative~ : Bool = false,
  regions? : (Bool, Json),
  confirmations~ : Bool = false,
) -> Int32 {
  guard base.fingerprint == candidate.fingerprint else {
    raise @engine.Invalid(
      "baseline and candidate must cover the same source frames and gaps",
    )
  }
  let before = @evaluation.evaluate(truth, base.events)
  let after = @evaluation.evaluate(truth, candidate.events)
  let changes = @evaluation.evaluate(base.events, candidate.events)
  let baseline_by_scene = Map([])
  for scene in before.scenes {
    baseline_by_scene[(scene.camera_id, scene.session_id)] = scene.metrics
  }
  let failures = []
  for scene in after.scenes {
    if baseline_by_scene.get((scene.camera_id, scene.session_id)) is Some(old) &&
      @evaluation.regression(old, scene.metrics) {
      failures.push("\{scene.camera_id}/\{scene.session_id}")
    }
  }
  let total_regression = @evaluation.regression(before.score, after.score)
  let limits_met = if negative {
    after.score.fp == 0
  } else {
    meets_crossing_limits(after.score)
  }
  let crossings_passed = limits_met && !total_regression && failures.is_empty()
  let passed = crossings_passed &&
    regions.map(result => result.0).unwrap_or(true)
  let report : Json = {
    "schema_version": 1,
    "data_fingerprint": base.fingerprint,
    "frames": base.frames,
    "baseline_bundle_id": base_bundle.id(),
    "candidate_bundle_id": next_bundle.id(),
    "baseline_gap_count": base.gap_count,
    "candidate_gap_count": candidate.gap_count,
    "event_tolerance_us": 500_000,
    "minimum_f1": @report.MINIMUM_F1,
    "maximum_count_wape": @report.MAXIMUM_COUNT_WAPE,
    "absolute_limits_met": limits_met,
    "max_metric_regression": @report.MAXIMUM_REGRESSION,
    "passed": passed,
    "overall_regression": total_regression,
    "regressed_scenes": failures,
    "baseline_confirmation_delay_us": @report.confirmation_delay_summary(
      base.confirmation_delays,
    ),
    "candidate_confirmation_delay_us": @report.confirmation_delay_summary(
      candidate.confirmation_delays,
    ),
    "baseline": before,
    "candidate": after,
    "changes": changes,
    "reference_changes": reference_changes(
      before,
      after,
      base.evidence,
      candidate.evidence,
    ),
  }
  if (base_bundle.schema_version >= 13 || next_bundle.schema_version >= 13) &&
    report is Object(fields) {
    fields["width_rejected"] = {
      "baseline": base.width_rejected,
      "candidate": candidate.width_rejected,
    }
    if regions is Some((_, { "camera_id": String(camera), .. })) {
      fields["width_filters"] = {
        "baseline": camera_width(base_bundle, camera),
        "candidate": camera_width(next_bundle, camera),
      }
    }
  }
  if next_bundle.schema_version >= 12 && report is Object(fields) {
    fields["timing_review"] = ToJson::to_json(@evaluation.timing_review(after))
  }
  if regions is Some((_, result)) && report is Object(fields) {
    fields["kind"] = "camera.audit"
    fields["negative_control"] = ToJson::to_json(negative)
    fields["crossings_passed"] = ToJson::to_json(crossings_passed)
    fields["occupancy"] = result
    if confirmations ||
      base_bundle.schema_version >= 18 ||
      next_bundle.schema_version >= 18 {
      fields["confirmation_trace"] = {
        "baseline": base.confirmation_trace(),
        "candidate": candidate.confirmation_trace(),
      }
    }
  }
  write_line(report)
  if passed {
    0
  } else {
    3
  }
}
