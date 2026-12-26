///|
test "shift counts sessions with events and groups lines across clock resets" {
  let store = Store::open(":memory:")
  defer (store.close() catch { _ => () })
  store.exec(
    (
      #|INSERT INTO events(id,camera,payload,created_s) VALUES
      #| ('before','road','{"session_id":"x","bundle_id":"a","rule_id":1,"direction":"left_to_right"}',99),
      #| ('first','road','{"session_id":"old","bundle_id":"a","rule_id":1,"direction":"left_to_right","pts_us":"9000000"}',100),
      #| ('other','gate','{"session_id":"x","bundle_id":"a","rule_id":1,"direction":"left_to_right"}',100),
      #| ('restart','road','{"session_id":"new","bundle_id":"a","rule_id":1,"direction":"left_to_right","pts_us":"0"}',100),
      #| ('reverse','road','{"session_id":"new","bundle_id":"a","rule_id":1,"direction":"right_to_left"}',102),
      #| ('rule','road','{"session_id":"new","bundle_id":"a","rule_id":2,"direction":"left_to_right"}',103),
      #| ('bundle','road','{"session_id":"new","bundle_id":"b","rule_id":1,"direction":"left_to_right"}',109),
      #| ('after','road','{"session_id":"x","bundle_id":"a","rule_id":1,"direction":"left_to_right"}',110)
    ),
  )
  store.exec(
    (
      #|INSERT INTO outbox(event_id,destination) VALUES
      #| ('first','local'),('other','local'),('after','local'),('bundle','local')
    ),
  )
  store.exec(
    (
      #|INSERT INTO gaps(payload,created_s) VALUES
      #| ('{"camera_id":"road","session_id":"old"}',99),
      #| ('{"camera_id":"road","session_id":"old"}',100),
      #| ('{"camera_id":"gate","session_id":"other"}',104),
      #| ('{"camera_id":"road","session_id":"no_event"}',109),
      #| ('{"camera_id":"road","session_id":"new"}',110)
    ),
  )
  assert_true(
    store.shift("road", 100L, 110L, limit=2)
    is {
      "camera_id": "road",
      "from_s": "100",
      "to_s": "110",
      "until": "8",
      "next_cursor": "4",
      "has_more": true,
      "retained_events": "5",
      "retained_gaps": "2",
      "session_count": "2",
      "outbox_pending": "2",
      "lines": [
        {
          "bundle_id": "a",
          "rule_id": 1,
          "direction": "left_to_right",
          "count": "2",
          "outbox_pending": "1",
          ..
        },
        {
          "bundle_id": "a",
          "rule_id": 1,
          "direction": "right_to_left",
          "count": "1",
          "outbox_pending": "0",
          ..
        },
        {
          "bundle_id": "a",
          "rule_id": 2,
          "direction": "left_to_right",
          "count": "1",
          "outbox_pending": "0",
          ..
        },
        {
          "bundle_id": "b",
          "rule_id": 1,
          "direction": "left_to_right",
          "count": "1",
          "outbox_pending": "1",
          ..
        },
      ],
      "events": [
        {
          "cursor": "2",
          "created_s": "100",
          "event": { "session_id": "old", "pts_us": "9000000", .. },
          ..
        },
        {
          "cursor": "4",
          "created_s": "100",
          "event": { "session_id": "new", "pts_us": "0", .. },
          ..
        },
      ],
      ..
    },
  )
  // A new event in the same UTC interval must wait for a fresh export.
  store.exec(
    (
      #|INSERT INTO events(id,camera,payload,created_s) VALUES
      #| ('late','road','{"session_id":"late","bundle_id":"c","rule_id":1,"direction":"left_to_right"}',108)
    ),
  )
  store.ack("first")
  assert_true(
    store.shift("road", 100L, 110L, after=4L, until=8L, limit=3)
    is {
      "until": "8",
      "next_cursor": "7",
      "has_more": false,
      "retained_events": "5",
      "session_count": "2",
      "outbox_pending": "1",
      "events": [
        { "cursor": "5", .. },
        { "cursor": "6", .. },
        { "cursor": "7", .. },
      ],
      ..
    },
  )
  assert_true(
    store.shift("road", 100L, 110L, after=7L, until=8L)
    is {
      "next_cursor": "7",
      "has_more": false,
      "retained_events": "5",
      "events": [],
      ..
    },
  )
  assert_true(
    store.shift("road", 100L, 110L, after=7L, until=999L)
    is {
      "until": "9",
      "next_cursor": "9",
      "retained_events": "6",
      "session_count": "3",
      ..
    },
  )
}

///|
test "a shift may contain only gaps and pruning preserves the event watermark" {
  let store = Store::open(":memory:")
  defer (store.close() catch { _ => () })
  store.exec(
    (
      #|INSERT INTO gaps(payload,created_s) VALUES ('{"camera_id":"road","session_id":"offline"}',1)
    ),
  )
  assert_true(
    store.shift("road", 0L, 2L)
    is {
      "until": "0",
      "next_cursor": "0",
      "has_more": false,
      "retained_events": "0",
      "retained_gaps": "1",
      "session_count": "0",
      "outbox_pending": "0",
      "events": [],
      "lines": [],
      ..
    },
  )
  store.exec(
    (
      #|INSERT INTO events(cursor,id,camera,payload,created_s) VALUES
      #| (9007199254740993,'old','road','{"session_id":"old","bundle_id":"a","rule_id":1,"direction":"left_to_right"}',1)
    ),
  )
  assert_true(
    store.shift("road", 0L, 2L)
    is {
      "next_cursor": "9007199254740993",
      "events": [{ "cursor": "9007199254740993", .. }],
      ..
    },
  )
  store.prune()
  assert_true(
    store.shift("road", 0L, 2L)
    is {
      "until": "9007199254740993",
      "retained_events": "0",
      "retained_gaps": "0",
      ..
    },
  )
}
