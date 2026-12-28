///|
/// Nearest-rank percentiles in media microseconds. Preserve emission order
/// so a later trace can still be paired with its original observations.
pub fn confirmation_delay_summary(delays : Array[Int64]) -> Json {
  let count = delays.length()
  if count == 0 {
    let missing : Int64? = None
    return { "samples": 0, "p50": missing, "p95": missing, "max": missing }
  }
  let sorted = delays.copy()
  sorted.sort()
  {
    "samples": count,
    "p50": sorted[(count - 1) / 2],
    "p95": sorted[p95_index(count)],
    "max": sorted[count - 1],
  }
}

///|
fn p95_index(count : Int32) -> Int32 {
  count - 1 - count / 20
}

///|
#derive(FromJson, ToJson)
priv struct Confirmation {
  rule_id : Int32
  direction : String
  pts_us : Int64
  confirmed_pts_us : Int64
}

///|
#derive(FromJson, ToJson)
priv struct Trace {
  baseline : Array[Confirmation]
  candidate : Array[Confirmation]
}

///|
fn Confirmation::delay(self : Confirmation) -> Int64 {
  self.confirmed_pts_us - self.pts_us
}

///|
/// A detector may report several identical crossings on one frame.
/// Validate their multiplicity before accepting either side's timings.
fn Events::validate_confirmation(
  self : Events,
  rows : Array[Confirmation],
  summary : Json,
  area : Scope,
) -> Unit raise {
  let observed = self.matched.map(m => m.candidate) + self.added
  guard rows.length() == observed.length() && rows.length() <= 50_000 else {
    raise @engine.Invalid("confirmation sample count differs from predictions")
  }
  let expected = observed.map(e => (e.rule_id, e.direction, e.pts_us))
  let actual = rows.map(e => (e.rule_id, e.direction, e.pts_us))
  expected.sort()
  actual.sort()
  guard actual == expected else {
    raise @engine.Invalid("confirmation trace differs from predictions")
  }
  let mut previous = area.start_us
  for row in rows {
    guard row.confirmed_pts_us >= previous &&
      row.confirmed_pts_us >= row.pts_us &&
      row.confirmed_pts_us <= area.end_us else {
      raise @engine.Invalid("invalid confirmation timestamp or emission order")
    }
    previous = row.confirmed_pts_us
  }
  guard confirmation_delay_summary(rows.map(e => e.delay())) == summary else {
    raise @engine.Invalid("confirmation summary differs from trace")
  }
}

///|
fn Audit::validate_trace(self : Audit, source : Json) -> Unit raise {
  guard source is Object(fields) && fields.contains("confirmation_trace") else {
    return
  }
  guard self.confirmation_trace is Some(trace) &&
    source
    is {
      "baseline_confirmation_delay_us": before,
      "candidate_confirmation_delay_us": after,
      ..
    } &&
    fields["confirmation_trace"] == @json.to_json(trace) else {
    raise @engine.Invalid("expected complete confirmation timing evidence")
  }
  self.baseline.validate_confirmation(trace.baseline, before, self.occupancy)
  self.candidate.validate_confirmation(trace.candidate, after, self.occupancy)
}

///|
priv struct LineLatency {
  limit_us : Int64
  mut worst_us : Int64?
  mut measured : Int32
  mut exceeded : Int32
}

///|
/// Check each clip independently. An idle lane has no measured delay.
/// Missed references and false positives still go through the count checks.
fn LineLatency::review(self : LineLatency, id : Int32, trace : Trace) -> Json? {
  let rows = trace.candidate.filter(row => row.rule_id == id)
  if rows.is_empty() {
    return None
  }
  rows.sort_by((a, b) => {
    (a.delay(), a.pts_us, a.direction).compare(
      (b.delay(), b.pts_us, b.direction),
    )
  })
  let limit = self.limit_us
  let p95 = rows[p95_index(rows.length())].delay()
  self.measured += 1
  self.worst_us = Some(self.worst_us.unwrap_or(0L).max(p95))
  if p95 <= limit {
    return None
  }
  self.exceeded += 1
  let slow = rows.filter(e => e.delay() > limit)
  let worst = []
  for i in 0..<slow.length().min(5) {
    worst.push(slow[slow.length() - 1 - i])
  }
  let before = trace.baseline.filter(e => e.rule_id == id)
  Some({
    "baseline": confirmation_delay_summary(before.map(e => e.delay())),
    "candidate": confirmation_delay_summary(rows.map(e => e.delay())),
    "over_limit": slow.length(),
    "slowest": worst,
  })
}
