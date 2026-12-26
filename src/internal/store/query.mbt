///|
pub fn Store::events(
  self : Store,
  after : Int64,
  camera : String?,
  limit : Int32,
  session? : String,
) -> Json raise {
  let (events, next) = self.page(false, after, camera, session, limit)
  { "events": events, "next_cursor": next }
}

///|
pub fn Store::gaps(
  self : Store,
  after : Int64,
  limit : Int32,
  camera? : String,
  session? : String,
) -> Json raise {
  let (gaps, next) = self.page(true, after, camera, session, limit)
  { "gaps": gaps, "next_cursor": next }
}

///|
fn Store::page(
  self : Store,
  gaps : Bool,
  after : Int64,
  camera : String?,
  session : String?,
  limit : Int32,
) -> (Array[Json], Int64) raise {
  let table = if gaps { "gaps" } else { "events" }
  let field = if gaps {
    "json_extract(payload,'$.camera_id')"
  } else {
    "camera"
  }
  let mut sql = "SELECT cursor,payload FROM \{table} WHERE cursor>?"
  let args : Array[@sqlite3.Value] = [Integer(after)]
  if camera is Some(id) {
    sql += " AND \{field}=?"
    args.push(Text(id))
  }
  if session is Some(id) {
    sql += " AND json_extract(payload,'$.session_id')=?"
    args.push(Text(id))
  }
  args.push(Integer(limit.to_int64()))
  let stmt = self.statement(sql + " ORDER BY cursor LIMIT ?", args)
  defer stmt.finalize()
  let rows = []
  let mut next = after
  while stmt.step() {
    next = stmt.column(index=0)
    let payload : String = stmt.column(index=1)
    rows.push(@json.parse(payload))
  }
  (rows, next)
}

///|
pub fn Store::occupancy(
  self : Store,
  camera : String?,
  limit : Int32,
  session? : String,
) -> Json raise {
  let mut sql =
    #|SELECT bundle, camera, session, segment, region, window, window_us, observed, occupied, vehicle_us, peak
    #|FROM occupancy WHERE 1
  let args : Array[@sqlite3.Value] = []
  if camera is Some(id) {
    sql += " AND camera=?"
    args.push(Text(id))
  }
  if session is Some(id) {
    sql += " AND session=?"
    args.push(Text(id))
  }
  args.push(Integer(limit.to_int64()))
  let stmt = self.statement(
    sql +
    " ORDER BY updated_s DESC, window DESC, camera, session, segment, region, bundle LIMIT ?",
    args,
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
          #|) AND NOT EXISTS (
          #| SELECT 1 FROM events e WHERE e.camera=sessions.camera
          #| AND json_extract(e.payload,'$.session_id')=sessions.session
          #|) AND NOT EXISTS (
          #| SELECT 1 FROM gaps g WHERE json_extract(g.payload,'$.camera_id')=sessions.camera
          #| AND json_extract(g.payload,'$.session_id')=sessions.session
          #|) AND NOT EXISTS (
          #| SELECT 1 FROM occupancy w WHERE w.camera=sessions.camera AND w.session=sessions.session
          #|)
        ),
      ] {
      self.exec(sql)
    }
  })
}
