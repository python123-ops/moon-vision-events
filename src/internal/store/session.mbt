///|
/// Keep the session statement open while reading all three aggregates.
/// SQLite then uses one read snapshot, including the pending outbox rows.
pub fn Store::session_summary(
  self : Store,
  camera : String,
  session : String,
) -> Json? raise {
  let stmt = self.statement(
    (
      #|SELECT s.seq,s.pts_us,a.session,a.online,
      #| (SELECT count(*) FROM gaps
      #|  WHERE json_extract(payload,'$.camera_id')=? AND json_extract(payload,'$.session_id')=?)
      #|FROM sessions s JOIN sources a ON a.camera=s.camera
      #|WHERE s.camera=? AND s.session=?
    ),
    [Text(camera), Text(session), Text(camera), Text(session)],
  )
  defer stmt.finalize()
  guard stmt.step() else { return None }
  let seq : Int64 = stmt.column(index=0)
  let pts : Int64 = stmt.column(index=1)
  let active : String = stmt.column(index=2)
  let online : Int64 = stmt.column(index=3)
  let gaps : Int64 = stmt.column(index=4)
  let (lines, total, pending) = self.line_counts(
    "e.camera=? AND json_extract(e.payload,'$.session_id')=?",
    [Text(camera), Text(session)],
  )
  Some({
    "camera_id": camera,
    "session_id": session,
    "current": active == session,
    "online": active == session && online == 1L,
    "last_seq": seq,
    "last_pts_us": pts,
    "retained_events": total,
    "outbox_pending": pending,
    "retained_gaps": gaps,
    "lines": lines,
    "regions": self.session_regions(camera, session),
  })
}

///|
fn Store::line_counts(
  self : Store,
  predicate : String,
  args : ArrayView[@sqlite3.Value],
) -> (Array[Json], Int64, Int64) raise {
  let stmt = self.statement(
    (
      $|SELECT json_extract(e.payload,'$.bundle_id'), json_extract(e.payload,'$.rule_id'),
      $| json_extract(e.payload,'$.direction'), count(*), count(o.event_id)
      $|FROM events e LEFT JOIN outbox o ON o.event_id=e.id
      $|WHERE \{predicate}
      $|GROUP BY 1,2,3 ORDER BY 1,2,3
    ),
    args,
  )
  defer stmt.finalize()
  let lines : Array[Json] = []
  let mut total = 0L
  let mut pending = 0L
  while stmt.step() {
    let bundle : String = stmt.column(index=0)
    let line : Int64 = stmt.column(index=1)
    let direction : String = stmt.column(index=2)
    let count : Int64 = stmt.column(index=3)
    let waiting : Int64 = stmt.column(index=4)
    total += count
    pending += waiting
    lines.push({
      "bundle_id": bundle,
      "rule_id": line.to_int(),
      "direction": direction,
      "count": count,
      "outbox_pending": waiting,
    })
  }
  (lines, total, pending)
}

///|
/// Only observed intervals contribute to the denominator. Disconnected
/// segments and partial windows may have different observation durations.
fn Store::session_regions(
  self : Store,
  camera : String,
  session : String,
) -> Array[Json] raise {
  let stmt = self.statement(
    (
      #|SELECT bundle, region, count(DISTINCT segment), sum(observed), sum(occupied),
      #| sum(vehicle_us), max(peak) FROM occupancy WHERE camera=? AND session=?
      #|GROUP BY bundle, region ORDER BY bundle, region
    ),
    [Text(camera), Text(session)],
  )
  defer stmt.finalize()
  let regions : Array[Json] = []
  while stmt.step() {
    let bundle : String = stmt.column(index=0)
    let region : Int64 = stmt.column(index=1)
    let segments : Int64 = stmt.column(index=2)
    let observed : Int64 = stmt.column(index=3)
    let occupied : Int64 = stmt.column(index=4)
    let vehicle_us : Int64 = stmt.column(index=5)
    let peak : Int64 = stmt.column(index=6)
    regions.push({
      "bundle_id": bundle,
      "region_id": region.to_int(),
      "observed_segments": segments,
      "observed_us": observed,
      "occupied_us": occupied,
      "vehicle_us": vehicle_us,
      "peak": peak,
      "occupancy_fraction": occupied.to_double() / observed.to_double(),
    })
  }
  regions
}
