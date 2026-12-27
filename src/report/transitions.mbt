///|
/// Absolute acceptance compares the same limits independently on each
/// bundle. The candidate must still pass the existing regression checks.
fn absolute_crossings(score : @evaluation.Score) -> Bool {
  if score.tp + score.fn_count == 0 {
    return score.fp == 0
  }
  score.f1 >= MINIMUM_F1 &&
  score.count_wape is Some(error) &&
  error <= MAXIMUM_COUNT_WAPE
}

///|
priv struct CheckedAudit {
  before : @evaluation.Score
  after : @evaluation.Score
  baseline_areas : Bool
  candidate_areas : Bool
  recovered : Int32
  lost : Int32
  early : Int32
  late : Int32
}

///|
/// Count unmatched labels with multiplicity. Each audit has already been
/// checked to contain exactly one camera, session and reference timeline.
fn shared_misses(
  before : Array[@evaluation.ReferenceEvent],
  after : Array[@evaluation.ReferenceEvent],
) -> Int32 {
  let remaining : Map[(Int32, String, Int64), Int32] = Map([])
  for e in before {
    let key = (e.rule_id, e.direction, e.pts_us)
    remaining[key] = remaining.get_or_default(key, 0) + 1
  }
  let mut both = 0
  for e in after {
    let key = (e.rule_id, e.direction, e.pts_us)
    let left = remaining.get_or_default(key, 0)
    if left > 0 {
      both += 1
      remaining[key] = left - 1
    }
  }
  both
}

///|
fn checked_audit(
  areas : (Bool, Bool),
  source : Json,
  before : @evaluation.EventReport,
  after : @evaluation.EventReport,
) -> CheckedAudit raise {
  let (baseline_areas, candidate_areas) = areas
  let hints = @evaluation.timing_review(after)
  if source is { "timing_review": supplied, .. } &&
    supplied != @json.to_json(hints) {
    raise @engine.Invalid("timing hints disagree with unmatched events")
  }
  let mut early = 0
  for hint in hints {
    if hint.offset_us < 0L {
      early += 1
    }
  }
  let common = shared_misses(before.missing, after.missing)
  let recovered = before.score.fn_count - common
  let lost = after.score.fn_count - common
  if source is { "reference_changes": changes, .. } {
    guard changes
      is {
        "matched_by_both": matched,
        "missed_by_both": missed,
        "recovered": Array(gains),
        "lost": Array(losses),
        "baseline_unmatched": Array(original),
        "candidate_unmatched": Array(current),
        ..
      } &&
      matched == @json.to_json(before.score.tp - lost) &&
      missed == @json.to_json(common) &&
      gains.length() == recovered &&
      losses.length() == lost &&
      original.length() == before.score.fp &&
      current.length() == after.score.fp else {
      raise @engine.Invalid("reference change counts disagree with events")
    }
  }
  {
    before: before.score,
    after: after.score,
    baseline_areas,
    candidate_areas,
    recovered,
    lost,
    early,
    late: hints.length() - early,
  }
}

///|
#derive(ToJson)
priv struct Transitions {
  mut both_pass : Int32
  mut gained_pass : Int32
  mut lost_pass : Int32
  mut neither_pass : Int32
  mut blocked_by_regression : Int32
  mut recovered : Int32
  mut lost : Int32
  mut early : Int32
  mut late : Int32
}

///|
fn Transitions::new() -> Transitions {
  {
    both_pass: 0,
    gained_pass: 0,
    lost_pass: 0,
    neither_pass: 0,
    blocked_by_regression: 0,
    recovered: 0,
    lost: 0,
    early: 0,
    late: 0,
  }
}

///|
fn Transitions::add(
  self : Transitions,
  clip : CheckedAudit,
  passed : Bool,
) -> Unit {
  let prior = absolute_crossings(clip.before) && clip.baseline_areas
  let current = absolute_crossings(clip.after) && clip.candidate_areas
  match (prior, current) {
    (true, true) => self.both_pass += 1
    (false, true) => self.gained_pass += 1
    (true, false) => self.lost_pass += 1
    (false, false) => self.neither_pass += 1
  }
  if current && !passed {
    self.blocked_by_regression += 1
  }
  self.recovered += clip.recovered
  self.lost += clip.lost
  self.early += clip.early
  self.late += clip.late
}
