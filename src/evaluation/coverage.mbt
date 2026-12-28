///|
/// A half-open interval in media time. "interior" denotes a hole between
/// observations, not a change in the occupancy label.
#derive(ToJson)
pub struct ObservationGap {
  position : String
  start_us : Int64
  end_us : Int64
}

///|
/// Duration totals cover every gap, even when only the five longest
/// examples are kept. A wholly unobserved clip counts as one gap.
#derive(ToJson)
pub struct RegionCoverage {
  region_id : Int32
  labelled_us : Int64
  observed_us : Int64
  unobserved_us : Int64
  coverage_fraction : Double
  gap_count : Int32
  longest_gaps : Array[ObservationGap]
}

///|
priv struct CoverageLog {
  start : Int64
  end : Int64
  mut cursor : Int64
  mut count : Int32
  largest : Array[ObservationGap]
}

///|
fn CoverageLog::new(start : Int64, end : Int64) -> CoverageLog {
  { start, end, cursor: start, count: 0, largest: [], }
}

///|
fn retain_gap(
  gaps : Array[ObservationGap],
  position : String,
  start : Int64,
  end : Int64,
) -> Unit {
  gaps.push({ position, start_us: start, end_us: end, })
  fn order(gap : ObservationGap) {
    (gap.start_us - gap.end_us, gap.start_us)
  }
  gaps.sort_by((a, b) => order(a).compare(order(b)))
  if gaps.length() > 5 {
    ignore(gaps.pop())
  }
}

///|
fn CoverageLog::observe(self : CoverageLog, start : Int64, end : Int64) -> Unit {
  let left = start.max(self.start)
  let right = end.min(self.end)
  guard right > left else { return }
  if left > self.cursor {
    let position = if self.cursor == self.start {
      "leading"
    } else {
      "interior"
    }
    retain_gap(self.largest, position, self.cursor, left)
    self.count += 1
  }
  self.cursor = right
}

///|
/// Read coverage without closing the observation stream. The trailing gap
/// can disappear if another frame is received after this call.
pub fn RegionAudit::coverage(
  self : RegionAudit,
) -> Array[RegionCoverage] raise @engine.VisionError {
  let ids = self.regions.keys().to_array()
  ids.sort()
  let result = []
  for id in ids {
    let region = self.regions[id]
    guard region.tracks.get((self.camera_id, self.session_id, id))
      is Some(track) &&
      track.coverage is Some(log) else {
      raise @engine.Invalid("expected an audit region with coverage tracking")
    }
    let gaps = log.largest.copy()
    let mut count = log.count
    if log.cursor < log.end {
      let position = if log.cursor == log.start { "whole" } else { "trailing" }
      retain_gap(gaps, position, log.cursor, log.end)
      count += 1
    }
    let observed = region.observed_us
    let labelled = region.labelled_us
    result.push({
      region_id: id,
      labelled_us: labelled,
      observed_us: observed,
      unobserved_us: labelled - observed,
      coverage_fraction: observed.to_double() / labelled.to_double(),
      gap_count: count,
      longest_gaps: gaps,
    })
  }
  result
}
