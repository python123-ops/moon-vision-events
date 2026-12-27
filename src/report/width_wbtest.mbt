///|
test "width report counters must agree with the input limit and enabled cameras" {
  let report = fixture()
  guard report is Object(row) else { fail("fixture") }
  row["width_rejected"] = { "baseline": "0", "candidate": "1" }
  assert_true(rejected([report.stringify()]))
  row["width_filters"] = {
    "baseline": @json.null,
    "candidate": { "min_width_at_bottom": 0.3, "horizon_y": 0.1 },
  }
  assert_false(rejected([report.stringify()]))
  for count in ["-1", "1.5", "01", "999999999999999999"] {
    row["width_rejected"] = { "baseline": "0", "candidate": count }
    assert_true(rejected([report.stringify()]))
  }
  row["width_rejected"] = { "baseline": "1", "candidate": "0" }
  assert_true(rejected([report.stringify()]))
  row["width_rejected"] = { "baseline": "0", "candidate": "0" }
  row["width_filters"] = {
    "baseline": @json.null,
    "candidate": { "min_width_at_bottom": 1.3, "horizon_y": 0.1 },
  }
  assert_true(rejected([report.stringify()]))
}
