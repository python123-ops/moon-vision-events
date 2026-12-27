///|
pub const MINIMUM_F1 = 0.90

///|
pub const MAXIMUM_COUNT_WAPE = 0.10

///|
pub const MINIMUM_COVERAGE = 0.99

///|
pub const MAXIMUM_OCCUPANCY_ERROR = 0.10

///|
pub const MAXIMUM_WINDOW_MAE = 0.10

///|
pub const MAXIMUM_REGRESSION = 0.02

///|
/// An improvement in false positives must not mask a large increase in
/// missed occupancy. Both rates use the same observed time denominator.
pub fn occupancy_failures(
  before : @evaluation.OccupancyScore,
  after : @evaluation.OccupancyScore,
) -> Array[String] {
  let failed = []
  if after.coverage_fraction < MINIMUM_COVERAGE {
    failed.push("coverage_fraction")
  }
  if !(after.error_fraction is Some(err) && err <= MAXIMUM_OCCUPANCY_ERROR) {
    failed.push("error_fraction")
  }
  if !(after.window_mae is Some(mae) && mae <= MAXIMUM_WINDOW_MAE) {
    failed.push("window_mae")
  }
  if before.error_fraction is Some(a) &&
    after.error_fraction is Some(b) &&
    b > a + MAXIMUM_REGRESSION {
    failed.push("error_regression")
  }
  if before.window_mae is Some(a) &&
    after.window_mae is Some(b) &&
    b > a + MAXIMUM_REGRESSION {
    failed.push("mae_regression")
  }
  let increase = after.false_negative_us - before.false_negative_us
  if increase.to_double() > MAXIMUM_REGRESSION * after.observed_us.to_double() {
    failed.push("missed_time_regression")
  }
  failed
}
