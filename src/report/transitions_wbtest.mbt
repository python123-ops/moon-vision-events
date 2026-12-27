///|
test "absolute passes, regression vetoes and recovered crossings stay distinct" {
  let improved = fixture(truth=true, predict=true)
  guard improved is Object(row) &&
    fixture(truth=true) is { "candidate": missed, .. } else {
    fail("invalid fixture")
  }
  row["baseline"] = missed
  let result = summarize([
    improved.stringify(),
    fixture(session="another", truth=true).stringify(),
    fixture(session="veto", missed=4).stringify(),
    fixture(session="empty", observed=0).stringify(),
  ])
  assert_true(
    result
    is {
      "passed_count": 1,
      "baseline": { "crossings_absolute": 3, "joint_absolute": 2, .. },
      "candidate": { "crossings_absolute": 3, "joint_absolute": 2, .. },
      "transitions": {
        "both_pass": 1,
        "gained_pass": 1,
        "lost_pass": 1,
        "neither_pass": 1,
        "blocked_by_regression": 1,
        "recovered": 1,
        "lost": 1,
        ..
      },
      "cameras": [
        { "transitions": { "lost_pass": 1, "gained_pass": 1, .. }, .. },
      ],
      ..
    },
  )
}

///|
test "duplicate labels are counted once per occurrence even when net TP is unchanged" {
  let event : @evaluation.ReferenceEvent = {
    camera_id: "gate",
    session_id: "one",
    rule_id: 1,
    direction: "left_to_right",
    pts_us: 0L,
  }
  let other = { ..event, rule_id: 2, }
  let labels = [event, event, event, other]
  let before = @evaluation.evaluate(labels, [event, other])
  let after = @evaluation.evaluate(labels, [event, event])
  let clip = checked_audit((true, true), {}, before, after)
  assert_eq(clip.lost, 1)
  assert_eq(clip.recovered, 1)
  assert_eq(clip.before.tp, clip.after.tp)
}

///|
test "summary reconstructs timing offsets and rejects altered or missing hints" {
  let report = fixture(span=2_000_000L, truth=true)
  guard report is Object(row) &&
    report is { "candidate": { "missing": [event], .. }, .. } else {
    fail("invalid fixture")
  }
  let origin : @evaluation.ReferenceEvent = @json.from_json(event)
  let late = { ..origin, pts_us: 630_000L, }
  let result = @evaluation.evaluate([origin], [late])
  row["candidate"] = result.to_json()
  let hints = @evaluation.timing_review(result)
  for legacy in [true, false] {
    if !legacy {
      row["timing_review"] = @json.to_json(hints)
    }
    assert_true(
      summarize([report.stringify()])
      is {
        "transitions": { "late": 1, "early": 0, "lost": 1, .. },
        "candidate": { "fp": 1, "fn_count": 1, .. },
        ..
      },
    )
  }
  row["timing_review"] = []
  assert_true(rejected([report.stringify()]))
  row["timing_review"] = [
    { "missing_index": 0, "added_index": 0, "offset_us": "-630000" },
  ]
  assert_true(rejected([report.stringify()]))
}

///|
test "summarize checks the match alignment and change totals, even at a perfect score" {
  let report = fixture(span=1_000_000L, truth=true, predict=true)
  guard report is Object(row) &&
    report is { "candidate": { "matched": [Object(pair)], .. }, .. } else {
    fail("invalid fixture")
  }
  pair["offset_us"] = "1"
  assert_true(rejected([report.stringify()]))
  pair["offset_us"] = "0"
  row["reference_changes"] = {
    "matched_by_both": 1,
    "missed_by_both": 0,
    "lost": [],
    "recovered": [],
    "candidate_unmatched": [],
    "baseline_unmatched": [],
  }
  assert_false(rejected([report.stringify()]))
  guard row["reference_changes"] is Object(changes) else {
    fail("invalid changes")
  }
  changes["matched_by_both"] = 2
  assert_true(rejected([report.stringify()]))
}
