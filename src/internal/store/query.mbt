///|
pub fn Store::events(
  self : Store,
  after : Int64,
  camera : String?,
  limit : Int32,
) -> Json raise {
  let selected = camera.map(id => @sqlite3.Text(id)).unwrap_or(Null)
  let stmt = self.statement(
    "SELECT cursor,payload FROM events WHERE cursor>? AND (? IS NULL OR camera=?) ORDER BY cursor LIMIT ?",
    [Integer(after), selected, selected, Integer(limit.to_int64())],
  )
  defer stmt.finalize()
  let events = []
  let mut next = after
  while stmt.step() {
    next = stmt.column(index=0)
    let payload : String = stmt.column(index=1)
    events.push(@json.parse(payload))
  }
  { "events": events, "next_cursor": next }
}

///|
pub fn Store::gaps(self : Store, after : Int64, limit : Int32) -> Json raise {
  let stmt = self.statement(
    "SELECT cursor,payload FROM gaps WHERE cursor>? ORDER BY cursor LIMIT ?",
    [Integer(after), Integer(limit.to_int64())],
  )
  defer stmt.finalize()
  let gaps = []
  let mut next = after
  while stmt.step() {
    next = stmt.column(index=0)
    let payload : String = stmt.column(index=1)
    gaps.push(@json.parse(payload))
  }
  { "gaps": gaps, "next_cursor": next }
}

///|
pub fn Store::occupancy(
  self : Store,
  camera : String?,
  limit : Int32,
) -> Json raise {
  let selected = camera.map(id => @sqlite3.Text(id)).unwrap_or(Null)
  let stmt = self.statement(
    (
      #|SELECT bundle, camera, session, segment, region, window, window_us, observed, occupied, vehicle_us, peak
      #|FROM occupancy WHERE (? IS NULL OR camera=?)
      #|ORDER BY updated_s DESC, window DESC, camera, session, segment, region, bundle LIMIT ?
    ),
    [selected, selected, Integer(limit.to_int64())],
  )
  defer stmt.finalize()
  let values : Array[Json] = []
  while stmt.step() {
    let bundle : String = stmt.column(index=0)
    let source : String = stmt.column(index=1)
    let session : String = stmt.column(index=2)
    let segment : Int64 = stmt.column(index=3)
    let region : Int64 = stmt.column(index=4)
    let window : Int64 = stmt.column(index=5)
    let window_us : Int64 = stmt.column(index=6)
    let observed : Int64 = stmt.column(index=7)
    let occupied : Int64 = stmt.column(index=8)
    let vehicle_us : Int64 = stmt.column(index=9)
    let peak : Int64 = stmt.column(index=10)
    values.push({
      "bundle_id": bundle,
      "camera_id": source,
      "session_id": session,
      "segment_first_seq": segment,
      "region_id": region,
      "window_start_us": window,
      "window_us": window_us,
      "observed_us": observed,
      "occupied_us": occupied,
      "vehicle_us": vehicle_us,
      "peak": peak,
      "occupancy_fraction": occupied.to_double() / observed.to_double(),
      "coverage_fraction": observed.to_double() / window_us.to_double(),
    })
  }
  { "windows": values }
}

///|
pub fn Store::sources(self : Store) -> Array[Json] raise {
  let stmt = self.statement(
    (
      #|SELECT a.camera,a.session,a.online,CAST(unixepoch('subsec')*1000-a.updated_ms AS INTEGER),s.seq
      #|FROM sources a JOIN sessions s ON a.camera=s.camera AND a.session=s.session
      #|ORDER BY a.camera
    ),
    [],
  )
  defer stmt.finalize()
  let sources : Array[Json] = []
  while stmt.step() {
    let camera : String = stmt.column(index=0)
    let session : String = stmt.column(index=1)
    let online : Int64 = stmt.column(index=2)
    let age : Int64 = stmt.column(index=3)
    let seq : Int64 = stmt.column(index=4)
    sources.push({
      "camera_id": camera,
      "session_id": session,
      "online": online == 1L,
      "age_ms": age.max(0L),
      "last_seq": seq,
    })
  }
  sources
}

///|
pub fn Store::prune(self : Store) -> Unit raise {
  self.transaction(() => {
    for
      sql in [
        (
          #|DELETE FROM events WHERE cursor IN (
          #| SELECT cursor FROM events e WHERE created_s<unixepoch()-604800
          #| AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.event_id=e.id) LIMIT 1000
          #|)
        ),
        "DELETE FROM gaps WHERE cursor IN (SELECT cursor FROM gaps WHERE created_s<unixepoch()-604800 LIMIT 1000)",
        "DELETE FROM occupancy WHERE updated_s<unixepoch()-604800",
        (
          #|DELETE FROM sessions WHERE updated_s<unixepoch()-604800 AND NOT EXISTS (
          #| SELECT 1 FROM sources a WHERE a.camera=sessions.camera AND a.session=sessions.session
          #|)
        ),
      ] {
      self.exec(sql)
    }
  })
}
