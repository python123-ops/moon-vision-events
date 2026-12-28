///|
pub(all) struct Delivery {
  event_id : String
  destination : String
  payload : String
  attempts : Int32
}

///|
pub fn Store::pending_count(self : Store) -> Int64 raise {
  self.scalar("SELECT count(*) FROM outbox")
}

///|
/// Only receiver-requested pauses cover a whole destination. Local retries
/// for individual failed events continue to use next_s independently.
let held_destinations =
  #|SELECT o.destination FROM outbox_holds h JOIN outbox o ON o.event_id=h.event_id
  #|WHERE h.until_ms > unixepoch('subsec') * 1000

///|
pub fn Store::throttled_count(self : Store) -> Int64 raise {
  self.scalar(
    "SELECT count(*) FROM outbox WHERE destination IN (\{held_destinations})",
  )
}

///|
pub fn Store::claim(self : Store) -> Delivery? raise {
  let stmt = self.statement(
    (
      #|SELECT o.event_id, o.destination, e.payload, o.attempts FROM outbox o
      #|JOIN events e ON e.id=o.event_id WHERE o.next_s<=unixepoch()
      $|AND o.destination NOT IN (\{held_destinations})
      #|ORDER BY o.next_s,e.cursor LIMIT 1
    ),
    [],
  )
  defer stmt.finalize()
  if stmt.step() {
    let attempts : Int64 = stmt.column(index=3)
    Some({
      event_id: stmt.column(index=0),
      destination: stmt.column(index=1),
      payload: stmt.column(index=2),
      attempts: attempts.to_int(),
    })
  } else {
    None
  }
}

///|
pub fn Store::ack(self : Store, event_id : String) -> Unit raise {
  self.transaction(() => {
    self.exec("DELETE FROM outbox WHERE event_id=?", args=[Text(event_id)])
    if self.db.changes() == 1L {
      self.increase("deliveries")
    }
  })
}

///|
pub fn Store::retry(
  self : Store,
  delivery : Delivery,
  retry_after_s~ : Int32 = 0,
) -> Unit raise {
  let delay = (1 << delivery.attempts.min(6)).min(30).to_int64()
  self.transaction(() => {
    self.exec(
      "UPDATE outbox SET attempts=min(attempts+1,31), next_s=unixepoch()+? WHERE event_id=?",
      args=[Integer(delay), Text(delivery.event_id)],
    )
    if self.db.changes() == 1L {
      if retry_after_s > 0 {
        self.exec(
          (
            #|INSERT INTO outbox_holds(event_id, until_ms)
            #|VALUES (?, CAST(round(unixepoch('subsec') * 1000) AS INTEGER) + ?)
            #|ON CONFLICT(event_id) DO UPDATE SET until_ms=max(until_ms,excluded.until_ms)
          ),
          args=[
            Text(delivery.event_id),
            Integer(retry_after_s.to_int64() * 1000L),
          ],
        )
      }
      self.increase("delivery_failures")
    }
  })
}

///|
pub(all) struct Counts {
  frames : Int64
  events : Int64
  gaps : Int64
  deliveries : Int64
  delivery_failures : Int64
  pending : Int64
  sqlite_pages : Int64
  sqlite_free_pages : Int64
}

///|
pub fn Store::counts(self : Store) -> Counts raise {
  {
    frames: self.scalar("SELECT value FROM counters WHERE name='frames'"),
    events: self.scalar("SELECT count(*) FROM events"),
    gaps: self.scalar("SELECT count(*) FROM gaps"),
    deliveries: self.scalar(
      "SELECT value FROM counters WHERE name='deliveries'",
    ),
    delivery_failures: self.scalar(
      "SELECT value FROM counters WHERE name='delivery_failures'",
    ),
    pending: self.pending_count(),
    sqlite_pages: self.scalar("PRAGMA page_count"),
    sqlite_free_pages: self.scalar("PRAGMA freelist_count"),
  }
}
