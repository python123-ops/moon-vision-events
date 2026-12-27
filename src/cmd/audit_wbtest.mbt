///|
fn occupancy_score_fixture() -> @evaluation.OccupancyScore {
  {
    labelled_us: 1000L,
    observed_us: 1000L,
    false_positive_us: 100L,
    false_negative_us: 0L,
    coverage_fraction: 1.0,
    error_fraction: Some(0.1),
    window_mae: Some(0.1),
    observed_windows: 1,
  }
}

///|
test "a lower total occupancy error cannot hide a missed-time regression" {
  let baseline = occupancy_score_fixture()
  let close = {
    ..baseline,
    false_negative_us: 20L,
    false_positive_us: 0L,
    error_fraction: Some(0.02),
    window_mae: Some(0.02),
  }
  assert_true(@report.occupancy_failures(baseline, close).is_empty())
  let regression = {
    ..close,
    false_negative_us: 21L,
    error_fraction: Some(0.021),
    window_mae: Some(0.021),
  }
  let failures = @report.occupancy_failures(baseline, regression)
  assert_eq(failures, ["missed_time_regression"])
  assert_eq(@report.occupancy_failures(close, baseline), [
    "error_regression", "mae_regression",
  ])
}

///|
test "audit rejects no coverage and accepts exact absolute thresholds" {
  let baseline = occupancy_score_fixture()
  assert_true(
    @report.occupancy_failures(baseline, {
      ..baseline,
      coverage_fraction: 0.99,
    }).is_empty(),
  )
  let empty = {
    ..baseline,
    coverage_fraction: 0.0,
    observed_us: 0L,
    observed_windows: 0,
    error_fraction: None,
    window_mae: None,
    false_positive_us: 0L,
  }
  assert_eq(@report.occupancy_failures(empty, empty), [
    "coverage_fraction", "error_fraction", "window_mae",
  ])
}
