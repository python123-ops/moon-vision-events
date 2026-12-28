///|
test "a receiver hold includes new events, isolates destinations and expires across restarts" {
  let store = Store::open(":memory:")
  defer (store.close() catch { _ => () })
  store.exec(
    (
      #|INSERT INTO events(id,camera,payload) VALUES
      #| ('a','north','{}'), ('b','south','{}'), ('c','north','{}')
    ),
  )
  store.exec(
    "INSERT INTO outbox(event_id,destination) VALUES ('a','one'),('b','two')",
  )
  // Upgrade a version 1 database with deliveries already pending.
  store.exec("DROP TABLE outbox_holds")
  store.prepare_schema()
  assert_eq(store.throttled_count(), 0L)
  guard store.claim() is Some(a) else { fail("missing initial delivery") }
  assert_eq(a.event_id, "a")
  store.retry(a, retry_after_s=60)
  store.exec("INSERT INTO outbox(event_id,destination) VALUES ('c','one')")
  store.prepare_schema()
  assert_eq(store.pending_count(), 3L)
  assert_eq(store.throttled_count(), 2L)
  assert_true(store.claim() is Some({ event_id: "b", attempts: 0, .. }))
  store.ack("b")
  assert_true(store.claim() is None)
  store.exec("UPDATE outbox SET next_s=0")
  assert_true(store.claim() is None)
  store.exec("UPDATE outbox_holds SET until_ms=0")
  assert_eq(store.throttled_count(), 0L)
  assert_true(store.claim() is Some({ event_id: "a", attempts: 1, .. }))
  store.ack("a")
  assert_eq(store.scalar("SELECT count(*) FROM outbox_holds"), 0L)
  // A stale failure must not resurrect an acknowledged row.
  store.retry(a, retry_after_s=60)
  assert_eq(store.throttled_count(), 0L)
  assert_eq(store.counts().delivery_failures, 1L)
  assert_true(store.claim() is Some({ event_id: "c", attempts: 0, .. }))
}

///|
test "transport backoff leaves new events to the same destination eligible" {
  let store = Store::open(":memory:")
  defer (store.close() catch { _ => () })
  store.exec(
    "INSERT INTO events(id,camera,payload) VALUES ('a','cam','{}'),('b','cam','{}')",
  )
  store.exec(
    "INSERT INTO outbox(event_id,destination,attempts) VALUES ('a','one',31),('b','one',0)",
  )
  guard store.claim() is Some(a) else { fail("missing initial delivery") }
  store.retry(a)
  assert_eq(store.throttled_count(), 0L)
  assert_true(store.claim() is Some({ event_id: "b", .. }))
  assert_eq(store.scalar("SELECT attempts FROM outbox WHERE event_id='a'"), 31L)
}
