///|
test "retired sessions keep pending event receipts until delivery and pruning" {
  let store = Store::open(":memory:")
  defer (store.close() catch { _ => () })
  store.exec("INSERT INTO sources VALUES ('road','new',1,0)")
  store.exec(
    "INSERT INTO sessions VALUES ('road','old',7,1200000,'digest',0),('road','new',1,0,'digest',0)",
  )
  store.exec(
    (
      #|INSERT INTO events(id,camera,payload,created_s) VALUES
      #| ('late','road','{"session_id":"old","bundle_id":"v1","direction":"left_to_right","rule_id":1}',0),
      #| ('other','road','{"session_id":"new","bundle_id":"v2","direction":"left_to_right","rule_id":1}',0)
    ),
  )
  store.exec("INSERT INTO outbox(event_id,destination) VALUES ('late','local')")
  store.prune()
  assert_true(
    store.session_summary("road", "old")
    is Some(
      {
        "current": false,
        "online": false,
        "retained_events": "1",
        "outbox_pending": "1",
        ..
      },
    ),
  )
  store.ack("late")
  store.exec(
    (
      #|INSERT INTO gaps(payload) VALUES ('{"camera_id":"road","session_id":"old"}')
    ),
  )
  store.prune()
  assert_true(
    store.session_summary("road", "old")
    is Some({ "retained_events": "0", "retained_gaps": "1", .. }),
  )
  store.exec("UPDATE gaps SET created_s=0")
  store.prune()
  assert_true(store.session_summary("road", "old") is None)
  assert_true(
    store.session_summary("road", "new")
    is Some({ "current": true, "online": true, "retained_events": "0", .. }),
  )
}

///|
test "reopening an existing schema adds indexes and keeps history and cursors" {
  let store = Store::open(":memory:")
  defer (store.close() catch { _ => () })
  store.exec("DROP INDEX events_session_cursor")
  store.exec("DROP INDEX gaps_session_cursor")
  store.exec("DROP INDEX events_camera_created")
  store.exec("DROP INDEX gaps_camera_created")
  store.exec("DROP INDEX occupancy_session")
  store.exec(
    (
      #|INSERT INTO gaps(cursor,payload) VALUES (42,'{"camera_id":"road","session_id":"old"}')
    ),
  )
  store.prepare_schema()
  store.prepare_schema()
  assert_eq(
    store.scalar(
      "SELECT count(*) FROM sqlite_schema WHERE type='index' AND name IN ('events_session_cursor','gaps_session_cursor','events_camera_created','gaps_camera_created','occupancy_session')",
    ),
    5L,
  )
  let page = store.gaps(41L, 2, camera="road", session="old")
  assert_true(
    page is { "gaps": [{ "session_id": "old", .. }], "next_cursor": "42", .. },
  )
}

///|
test "session occupancy weights partial windows and keeps versions distinct" {
  let store = Store::open(":memory:")
  defer (store.close() catch { _ => () })
  store.exec("INSERT INTO sources VALUES ('road','run',1,0)")
  store.exec("INSERT INTO sessions VALUES ('road','run',42,7000000,'digest',0)")
  store.exec(
    (
      #|INSERT INTO occupancy VALUES
      #| ('a','road','run',1,1,0,1000000,100000,100000,200000,2,0),
      #| ('a','road','run',4,1,0,1000000,300000,0,0,0,0),
      #| ('a','road','run',4,1,1000000,1000000,400000,100000,100000,1,0),
      #| ('b','road','run',9,1,0,1000000,500000,0,0,0,0),
      #| ('a','road','other',1,1,0,1000000,1000000,0,0,0,0)
    ),
  )
  assert_true(
    store.session_summary("road", "run")
    is Some(
      {
        "regions": [
          {
            "bundle_id": "a",
            "observed_segments": "2",
            "observed_us": "800000",
            "occupied_us": "200000",
            "vehicle_us": "300000",
            "peak": "2",
            "occupancy_fraction": 0.25,
            ..
          },
          { "bundle_id": "b", "observed_us": "500000", .. },
        ],
        ..
      },
    ),
  )
}
