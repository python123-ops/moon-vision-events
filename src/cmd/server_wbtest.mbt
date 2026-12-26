///|
test "shift filters preserve decimal UTC seconds and 64-bit cursors" {
  let first = read_shift_query("camera=gate-1&from_s=0&to_s=4102444800")
  assert_eq(first.camera, "gate-1")
  assert_eq(first.from_s, 0L)
  assert_eq(first.to_s, 4_102_444_800L)
  assert_eq(first.limit, 100)
  assert_eq(first.after, 0L)
  assert_eq(first.until, None)
  let last = read_shift_query(
    "camera=gate&to_s=2&from_s=1&limit=500&after=9007199254740993&until=9223372036854775807",
  )
  assert_eq(last.limit, 500)
  assert_eq(last.after, 9_007_199_254_740_993L)
  assert_eq(last.until, Some(9_223_372_036_854_775_807L))
}

///|
test "shift filters reject invalid ranges, cursor bounds and ambiguous parameters" {
  let valid = "camera=road&from_s=1&to_s=2"
  for
    query in [
      "",
      "from_s=1&to_s=2",
      "camera=road&to_s=2",
      "camera=road&from_s=1",
      "camera=a/b&from_s=1&to_s=2",
      "camera=road&from_s=-1&to_s=2",
      "camera=road&from_s=1&to_s=1",
      "camera=road&from_s=2&to_s=1",
      "camera=road&from_s=1&to_s=9223372036854775808",
      valid + "&from_s=0",
      valid + "&camera=gate",
      valid + "&session=old",
      valid + "&until",
      valid + "&until=1=2",
      valid + "&after=",
      valid + "&after=+1",
      valid + "&after=0x1",
      valid + "&after=1_2",
      valid + "&after=2&until=1",
      valid + "&until=-1",
      valid + "&limit=1.0",
      valid + "&limit=0",
      valid + "&limit=501",
      valid + "&limit=4294967297",
    ] {
    try read_shift_query(query) catch {
      ClientError(400, _) => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid shift query \{query}")
    }
  }
}

///|
test "existing session routes keep their own parameter set" {
  let query = "camera=road&session=old"
  assert_eq(read_query(query, summary=true).session, Some("old"))
  assert_eq(read_query(query + "&after=7").after, 7L)
  for
    raw in [
      query + "&after=0",
      query + "&until=7",
      query + "&from_s=1",
      query + "&camera=gate",
    ] {
    try read_query(raw, summary=true) catch {
      ClientError(400, _) => ()
      err => raise err
    } noraise {
      _ => fail("accepted invalid session summary query \{raw}")
    }
  }
}
