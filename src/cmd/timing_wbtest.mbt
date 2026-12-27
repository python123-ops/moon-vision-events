///|
test "mutual timing hints retain the original mismatches and signed offsets" {
  let r = @evaluation.evaluate(
    [
      review_event(9_000_000L),
      review_event(1_000_000L),
      review_event(5_000_000L),
    ],
    [
      review_event(5_500_000L),
      review_event(380_626L),
      review_event(10_000_000L),
    ],
  )
  let unchanged = r.to_json()
  let hints = @evaluation.timing_review(r)
  assert_eq(hints.length(), 2)
  assert_eq(hints[0].missing_index, 0)
  assert_eq(hints[0].added_index, 0)
  assert_eq(hints[0].offset_us, -619_374L)
  assert_eq(hints[1].missing_index, 1)
  assert_eq(hints[1].added_index, 1)
  assert_eq(hints[1].offset_us, 1_000_000L)
  assert_eq(r.to_json(), unchanged)
  assert_eq(r.score.tp, 1)
  assert_eq(r.score.fp, 2)
  assert_eq(r.score.fn_count, 2)
}

///|
test "do not pair crowded windows or reuse a prediction for two missed labels" {
  let center = review_event(1_000_000L)
  let early = review_event(200_000L)
  let late = review_event(1_600_000L)
  for crowd in [[early, early], [early, late], [late, late]] {
    assert_true(
      @evaluation.timing_review(@evaluation.evaluate([center], crowd)).is_empty(),
    )
    assert_true(
      @evaluation.timing_review(@evaluation.evaluate(crowd, [center])).is_empty(),
    )
  }
  assert_true(
    @evaluation.timing_review(@evaluation.evaluate([center], [])).is_empty(),
  )
  assert_true(
    @evaluation.timing_review(@evaluation.evaluate([], [early])).is_empty(),
  )
  assert_true(
    @evaluation.timing_review(@evaluation.evaluate([early], [late])).is_empty(),
  )
}

///|
test "time hints stay within one camera, session, direction and line" {
  let a = review_event(900_000L)
  let b = review_event(200_000L)
  let late = review_event(6_000_001L, rule=2)
  for
    other in [
      { ..b, camera_id: "other", },
      { ..b, session_id: "second", },
      { ..b, direction: "right_to_left", },
      { ..b, rule_id: 2, },
    ] {
    let report = @evaluation.evaluate([a, late], [
      other,
      review_event(5_000_001L, rule=2),
    ])
    let hints = @evaluation.timing_review(report)
    assert_eq(hints.length(), 1)
    let hint = hints[0]
    assert_eq(report.missing[hint.missing_index].rule_id, 2)
    assert_eq(report.added[hint.added_index].pts_us, 5_000_001L)
    assert_eq(hint.offset_us, -1_000_000L)
  }
}
