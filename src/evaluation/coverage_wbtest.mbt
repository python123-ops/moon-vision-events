///|
fn coverage_labels() -> RegionAudit raise {
  let labels =
    #|[
    #|  {"camera_id":"gate","session_id":"clip","region_id":1,"start_us":100000,"end_us":500000,"occupied":false},
    #|  {"camera_id":"gate","session_id":"clip","region_id":1,"start_us":500000,"end_us":1100000,"occupied":true}
    #|]
  RegionAudit::parse(labels, labelled_bundle())
}

///|
test "a lone frame does not prove that the interval was empty" {
  let audit = coverage_labels()
  let result = audit.coverage()[0]
  assert_eq(result.unobserved_us, 1_000_000L)
  assert_eq(result.coverage_fraction, 0.0)
  assert_eq(result.gap_count, 1)
  assert_eq(result.longest_gaps[0].position, "whole")
  assert_eq(result.longest_gaps[0].start_us, 100_000L)
  assert_eq(result.longest_gaps[0].end_us, 1_100_000L)
}

///|
test "leading and interior gaps survive a final observation across a window boundary" {
  let audit = coverage_labels()
  let region = audit.regions[1]
  region.observe(slice(0L, 300_000L, false), 440_000L)
  region.observe(slice(0L, 400_000L, true), 960_000L)
  let partial = audit.coverage()[0]
  assert_eq(partial.gap_count, 3)
  assert_eq(partial.longest_gaps[0].position, "trailing")
  assert_eq(partial.longest_gaps[1].position, "interior")
  assert_eq(partial.longest_gaps[2].position, "leading")
  assert_eq(partial.unobserved_us, 300_000L)
  assert_eq(audit.coverage()[0].gap_count, 3)
  region.observe(slice(0L, 40_000L, true), 1_100_000L)
  region.observe(slice(1_000_000L, 100_000L, true), 1_100_000L)
  let latest = audit.coverage()[0]
  assert_eq(latest.gap_count, 2)
  assert_eq(latest.unobserved_us, 160_000L)
  assert_eq(latest.coverage_fraction, region.score().coverage_fraction)
  assert_eq(latest.longest_gaps[0].start_us, 440_000L)
  assert_eq(latest.longest_gaps[0].end_us, 560_000L)
  assert_eq(partial.longest_gaps[0].position, "trailing")
}

///|
test "a real closing frame removes a 40 ms gap without extending the label" {
  let audit = coverage_labels()
  let region = audit.regions[1]
  region.observe(slice(0L, 1_000_000L, true), 1_000_000L)
  region.observe(slice(1_000_000L, 60_000L, true), 1_060_000L)
  let before = audit.coverage()[0]
  assert_eq(before.unobserved_us, 40_000L)
  assert_eq(before.longest_gaps[0].position, "trailing")
  assert_eq(before.longest_gaps[0].start_us, 1_060_000L)
  region.observe(slice(1_000_000L, 120_000L, true), 1_180_000L)
  let after = audit.coverage()[0]
  assert_eq(after.observed_us, 1_000_000L)
  assert_eq(after.coverage_fraction, 1.0)
  assert_eq(after.gap_count, 0)
  assert_true(after.longest_gaps.is_empty())
}

///|
test "retain the five longest examples but include every gap in totals" {
  let audit = coverage_labels()
  let region = audit.regions[1]
  for i in 1..<=8 {
    region.observe(
      slice(0L, 60_000L, false),
      100_000L + 100_000L * i.to_int64(),
    )
  }
  let result = audit.coverage()[0]
  assert_eq(result.unobserved_us, 520_000L)
  assert_eq(result.gap_count, 9)
  assert_eq(result.longest_gaps.length(), 5)
  assert_eq(result.longest_gaps[0].start_us, 900_000L)
  assert_eq(result.longest_gaps[1].start_us, 100_000L)
  assert_eq(result.longest_gaps[4].start_us, 400_000L)
}
