///|
test "only 429 and 503 delay-seconds pause a receiver" {
  for code in [429, 503] {
    assert_eq(retry_after_seconds(code, Some(" \t0030\t ")), 30)
    assert_eq(retry_after_seconds(code, Some("86400")), 86_400)
    assert_eq(
      retry_after_seconds(code, Some("99999999999999999999999")),
      86_400,
    )
    assert_eq(retry_after_seconds(code, None), 0)
    for
      raw in [
        "0", "", " ", "-4", "+4", "0x10", "1.2", "2 3", "60,60", "999999999x", "Wed, 21 Oct 2015 07:28:00 GMT",
      ] {
      assert_eq(retry_after_seconds(code, Some(raw)), 0)
    }
  }
  for code in [200, 301, 404, 500, 502] {
    assert_eq(retry_after_seconds(code, Some("30")), 0)
  }
}
