///|
/// A reference is a labelled instant, not a neighbourhood in time. Matching
/// to the detector has already applied the tolerance once.
fn review_key(event : @evaluation.ReferenceEvent) -> String {
  "\{event.camera_id}/\{event.session_id}/\{event.rule_id}/\{event.direction}/\{event.pts_us}"
}

///|
#derive(ToJson)
priv struct ReviewEvidence {
  event_id : String
  track_id : Int32
  segment_first_seq : Int32
  raw_contact_us : Int64?
  evidence_from_seq : Int32
  evidence_to_seq : Int32
  confirmation_xyxy : Array[Double]
}

///|
priv struct EvidenceIndex {
  by_time : Map[String, ReviewEvidence?]
}

///|
fn EvidenceIndex::record(
  self : EvidenceIndex,
  event : @evaluation.ReferenceEvent,
  evidence : ReviewEvidence,
) -> Unit {
  let key = review_key(event)
  // Two predictions at the same instant cannot be distinguished by the
  // scorer. Do not attribute a particular track to either one.
  self.by_time[key] = if self.by_time.contains(key) {
    None
  } else {
    Some(evidence)
  }
}

///|
#derive(ToJson)
priv struct ChangedMatch {
  reference : @evaluation.ReferenceEvent
  observed : @evaluation.ReferenceEvent
  offset_us : Int64
  evidence : ReviewEvidence?
}

///|
fn exclusive_matches(
  side : Array[@evaluation.Match],
  other : Array[@evaluation.Match],
  index : EvidenceIndex,
) -> Array[ChangedMatch] {
  let remaining : Map[String, Int32] = Map([])
  for item in other {
    let key = review_key(item.reference)
    remaining[key] = remaining.get_or_default(key, 0) + 1
  }
  let changed = []
  for item in side {
    let key = review_key(item.reference)
    let count = remaining.get_or_default(key, 0)
    if count > 0 {
      remaining[key] = count - 1
    } else {
      changed.push({
        reference: item.reference,
        observed: item.candidate,
        offset_us: item.offset_us,
        evidence: index.by_time.get_or_default(review_key(item.candidate), None),
      })
    }
  }
  changed
}

///|
#derive(ToJson)
priv struct UnmatchedPrediction {
  observed : @evaluation.ReferenceEvent
  evidence : ReviewEvidence?
}

///|
fn EvidenceIndex::unmatched(
  self : EvidenceIndex,
  events : Array[@evaluation.ReferenceEvent],
) -> Array[UnmatchedPrediction] {
  events.map(event => {
    observed: event,
    evidence: self.by_time.get_or_default(review_key(event), None),
  })
}

///|
/// Both scores use the same reference array. Count duplicate labels with
/// multiplicity, even when two vehicles cross within a single video frame.
fn reference_changes(
  before : @evaluation.EventReport,
  after : @evaluation.EventReport,
  baseline : EvidenceIndex,
  candidate : EvidenceIndex,
) -> Json {
  let lost = exclusive_matches(before.matched, after.matched, baseline)
  let recovered = exclusive_matches(after.matched, before.matched, candidate)
  {
    "matched_by_both": before.score.tp - lost.length(),
    "missed_by_both": before.score.fn_count - recovered.length(),
    "lost": lost,
    "recovered": recovered,
    "baseline_unmatched": baseline.unmatched(before.added),
    "candidate_unmatched": candidate.unmatched(after.added),
  }
}
