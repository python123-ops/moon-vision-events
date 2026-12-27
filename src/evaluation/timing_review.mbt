///|
/// Zero-based indices into candidate.missing and candidate.added. A hint
/// keeps both errors in the score and makes no claim about vehicle identity.
#derive(ToJson)
pub(all) struct TimingHint {
  missing_index : Int32
  added_index : Int32
  offset_us : Int64
}

///|
pub extend TimingHint with ToJson::{to_json}

///|
/// The evaluator emits both residual lists in group and timestamp order.
/// Sweep a one-second window across the opposite list. Duplicate timestamps
/// and crowded windows are ambiguous, even when one event is closer.
fn isolated_neighbors(
  events : Array[ReferenceEvent],
  others : Array[ReferenceEvent],
) -> Array[Int32] {
  let groups = others.map(e => e.group())
  let mut first = 0
  let mut end = 0
  events.map(event => {
    let key = event.group()
    while first < others.length() &&
          (
            groups[first] < key ||
            (
              groups[first] == key &&
              others[first].pts_us < event.pts_us - 1_000_000L
            )
          ) {
      first += 1
    }
    end = end.max(first)
    while end < others.length() &&
          groups[end] == key &&
          others[end].pts_us <= event.pts_us + 1_000_000L {
      end += 1
    }
    if end == first + 1 {
      first
    } else {
      -1
    }
  })
}

///|
/// Find mutually isolated errors in a report from evaluate with the default
/// 500 ms tolerance. Preserve the evaluator's group and time order.
pub fn timing_review(report : EventReport) -> Array[TimingHint] {
  guard !report.missing.is_empty() && !report.added.is_empty() else {
    return []
  }
  let predictions = isolated_neighbors(report.missing, report.added)
  let labels = isolated_neighbors(report.added, report.missing)
  let hints = []
  for i, j in predictions {
    if j >= 0 && labels[j] == i {
      let offset = report.added[j].pts_us - report.missing[i].pts_us
      if offset.abs() > 500_000L {
        hints.push({ missing_index: i, added_index: j, offset_us: offset, })
      }
    }
  }
  hints
}
