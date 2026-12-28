///|
fn review_event(t : Int64, rule~ : Int32 = 1) -> @evaluation.ReferenceEvent {
  {
    camera_id: "gate",
    session_id: "clip",
    rule_id: rule,
    direction: "left_to_right",
    pts_us: t,
  }
}

///|
fn review_evidence(track : Int32) -> ReviewEvidence {
  {
    event_id: "event-\{track}",
    track_id: track,
    segment_first_seq: 1,
    raw_contact_us: None,
    evidence_from_seq: 5,
    evidence_to_seq: 7,
    confirmation_xyxy: [12.0, 12.0, 26.0, 32.0],
  }
}

///|
test "review distinguishes adjacent labels even though the two predictions match" {
  let truth = [review_event(100_000L), review_event(200_000L)]
  let first = review_event(120_000L)
  let last = review_event(170_000L)
  let before = @evaluation.evaluate(truth, [first])
  let after = @evaluation.evaluate(truth, [last])
  assert_eq(@evaluation.evaluate([first], [last]).score.tp, 1)
  let index : EvidenceIndex = { by_time: Map([]), }
  index.record(first, review_evidence(7))
  index.record(last, review_evidence(8))
  let lost = exclusive_matches(before.matched, after.matched, index)
  let gained = exclusive_matches(after.matched, before.matched, index)
  assert_eq(lost.length(), 1)
  assert_eq(lost[0].reference.pts_us, 100_000L)
  assert_eq(lost[0].evidence.unwrap().track_id, 7)
  assert_eq(gained.length(), 1)
  assert_eq(gained[0].reference.pts_us, 200_000L)
  assert_eq(gained[0].offset_us, -30_000L)
  assert_eq(gained[0].evidence.unwrap().track_id, 8)
}

///|
test "review preserves multiplicity and never invents an ambiguous track" {
  let a = review_event(100_000L)
  let b = review_event(100_000L, rule=2)
  let truth = [a, a, a, b]
  let before = @evaluation.evaluate(truth, [a, b])
  let after = @evaluation.evaluate(truth, [a, a])
  let index : EvidenceIndex = { by_time: Map([]), }
  index.record(a, review_evidence(7))
  index.record(b, review_evidence(9))
  index.record(a, review_evidence(8))
  let gained = exclusive_matches(after.matched, before.matched, index)
  let lost = exclusive_matches(before.matched, after.matched, index)
  assert_eq(gained.length(), 1)
  assert_eq(gained[0].reference.rule_id, 1)
  assert_true(gained[0].evidence is None)
  assert_eq(lost.length(), 1)
  assert_eq(lost[0].reference.rule_id, 2)
  assert_eq(lost[0].evidence.unwrap().track_id, 9)
  let unmatched = index.unmatched([a, b])
  assert_true(unmatched[0].evidence is None)
  assert_eq(unmatched[1].evidence.unwrap().confirmation_xyxy[0], 12.0)
  assert_eq(
    exclusive_matches(before.matched, before.matched, index).length(),
    0,
  )
}
