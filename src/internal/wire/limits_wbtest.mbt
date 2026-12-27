///|
test "bound nested containers without counting quoted brackets or escaped quotes" {
  let raw =
    #|{"k":["\"[[[", "\\", "]}"]}
  guard parse(raw, 2) is { "k": Array(xs), .. } else { fail("expected array") }
  assert_eq(xs.length(), 3)
  try parse(raw, 1) catch {
    TooDeep => ()
    e => raise e
  } noraise {
    _ => fail("accepted excess depth")
  }
}

///|
test "reject duplicate decoded keys and malformed documents" {
  for raw in ["{\"a\":1,\"\\u0061\":2}", "{", "[}", "[]{}"] {
    try parse(raw, 8) catch {
      _ => ()
    } noraise {
      _ => fail("invalid document accepted")
    }
  }
}
