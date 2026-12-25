///|
test "a nearby prediction belongs to the closer of two consecutive vehicles" {
  let report = evaluate([reference(7115692L), reference(7234400L)], [
    reference(7249454L),
  ])
  assert_eq(report.score.tp, 1)
  assert_eq(report.score.fn_count, 1)
  assert_eq(report.missing[0].pts_us, 7115692L)
  assert_eq(report.matched[0].offset_us, 15054L)
  let reversed = evaluate([reference(7249454L)], [
    reference(7115692L),
    reference(7234400L),
  ])
  assert_eq(reversed.added[0].pts_us, 7115692L)
  assert_eq(reversed.matched[0].offset_us, -15054L)
}

///|
test "matching both vehicles takes priority over a locally closest pair" {
  let report = evaluate([reference(0L), reference(400000L)], [
    reference(398000L),
    reference(900000L),
  ])
  assert_eq(report.score.tp, 2)
  assert_eq(report.matched[0].offset_us, 398000L)
  assert_eq(report.matched[1].offset_us, 500000L)
}

///|
test "timing refinement agrees with exhaustive pairing on small runs" {
  for a in 0..<32 {
    for b in 0..<32 {
      let truth = []
      let predictions = []
      for i in 0..<5 {
        if (a & (1 << i)) != 0 {
          truth.push(reference(i.to_int64() * 10L))
        }
        if (b & (1 << i)) != 0 {
          predictions.push(reference(i.to_int64() * 9L + 2L))
        }
      }
      fn optimum(i : Int32, j : Int32) -> (Int32, Int64) {
        if i == truth.length() || j == predictions.length() {
          return (0, 0L)
        }
        let left = optimum(i + 1, j)
        let right = optimum(i, j + 1)
        let skip = if left > right { left } else { right }
        let delta = (truth[i].pts_us - predictions[j].pts_us).abs()
        if delta > 12L {
          return skip
        }
        let (count, reward) = optimum(i + 1, j + 1)
        let take = (count + 1, reward - delta)
        if take > skip {
          take
        } else {
          skip
        }
      }
      let report = evaluate(truth, predictions, tolerance_us=12L)
      let mut error = 0L
      for pair in report.matched {
        error += pair.offset_us.abs()
      }
      assert_eq((report.score.tp, -error), optimum(0, 0))
      assert_eq(report.score.tp + report.score.fn_count, truth.length())
      assert_eq(report.score.tp + report.score.fp, predictions.length())
    }
  }
}

///|
test "dense simultaneous detections use bounded work and keep multiplicity" {
  let a = Array::make(257, reference(0L))
  let b = Array::make(258, reference(0L))
  a.push(reference(9000000L))
  b.push(reference(9000000L))
  let report = evaluate(a, b, tolerance_us=0L)
  assert_eq(report.score.tp, 258)
  assert_eq(report.score.fp, 1)
  assert_eq(report.score.fn_count, 0)
  assert_eq(report.matched[257].reference.pts_us, 9000000L)
}
