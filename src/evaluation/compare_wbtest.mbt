///|
fn reference(
  time : Int64,
  camera~ : String = "gate",
  direction~ : String = "left_to_right",
) -> ReferenceEvent {
  {
    camera_id: camera,
    session_id: "clip",
    rule_id: 1,
    direction,
    pts_us: time,
  }
}

///|
test "one-to-one event matching and weighted count error" {
  let truth = [
    reference(100_000L),
    reference(600_000L),
    reference(700_000L, camera="other"),
  ]
  let candidate = [
    reference(300_000L),
    reference(1_000_000L),
    reference(1_100_000L),
    reference(700_000L, camera="other", direction="right_to_left"),
  ]
  let result = evaluate(truth, candidate)
  assert_eq(result.score.tp, 2)
  assert_eq(result.score.fp, 2)
  assert_eq(result.score.fn_count, 1)
  assert_eq(result.score.count_wape, Some(1.0))
  assert_eq(result.missing.length(), 1)
  assert_eq(result.added.length(), 2)
}
