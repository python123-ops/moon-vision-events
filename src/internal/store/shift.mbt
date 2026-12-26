///|
/// The UTC interval is based on gateway writes. Each session has its own
/// media clock, so its frame times cannot be combined into a shift.
pub fn Store::shift(
  self : Store,
  camera : String,
  from_s : Int64,
  to_s : Int64,
  after~ : Int64 = 0L,
  until? : Int64,
  limit~ : Int32 = 100,
) -> Json raise {
  // Keep this statement active to read the counts and page from one snapshot.
  // The AUTOINCREMENT sequence survives pruning. Only event inserts are
  // bounded by until. Gap counts and delivery state are fresh on each request.
  let snapshot = self.statement(
    (
      #|SELECT coalesce((SELECT seq FROM sqlite_sequence WHERE name='events'),0),
      #| (SELECT count(*) FROM gaps WHERE json_extract(payload,'$.camera_id')=?
      #|  AND created_s>=? AND created_s<?)
    ),
    [Text(camera), Integer(from_s), Integer(to_s)],
  )
  defer snapshot.finalize()
  ignore(snapshot.step())
  let latest : Int64 = snapshot.column(index=0)
  let gaps : Int64 = snapshot.column(index=1)
  let until = match until {
    Some(cursor) if cursor < latest => cursor
    _ => latest
  }
  let predicate = "e.camera=? AND e.created_s>=? AND e.created_s<? AND e.cursor<=?"
  let window : Array[@sqlite3.Value] = [
    Text(camera),
    Integer(from_s),
    Integer(to_s),
  ]
  let args : Array[@sqlite3.Value] = [..window, Integer(until)]
  // ORDER BY cursor can select the camera/cursor index. Restrict that scan
  // to the actual cursor span even for a narrow interval or an empty shift.
  let span = self.statement(
    (
      $|SELECT count(DISTINCT json_extract(e.payload,'$.session_id')),
      $| coalesce(min(e.cursor),0),coalesce(max(e.cursor),0)
      $|FROM events e WHERE \{predicate}
    ),
    args,
  )
  defer span.finalize()
  ignore(span.step())
  let sessions : Int64 = span.column(index=0)
  let first : Int64 = span.column(index=1)
  let last : Int64 = span.column(index=2)
  let (lines, total, pending) = self.line_counts(predicate, args)
  let lower = if after < first { first - 1L } else { after }
  let page = self.statement(
    (
      $|SELECT e.cursor,e.created_s,e.payload FROM events e
      $|WHERE \{predicate} AND e.cursor>? ORDER BY e.cursor LIMIT ?
    ),
    [..window, Integer(last), Integer(lower), Integer(limit.to_int64() + 1L)],
  )
  defer page.finalize()
  let events : Array[Json] = []
  let mut next = after
  while events.length() < limit && page.step() {
    next = page.column(index=0)
    let created_s : Int64 = page.column(index=1)
    let payload : String = page.column(index=2)
    events.push({
      "cursor": next,
      "created_s": created_s,
      "event": @json.parse(payload),
    })
  }
  let more = events.length() == limit && page.step()
  {
    "camera_id": camera,
    "from_s": from_s,
    "to_s": to_s,
    "until": until,
    "next_cursor": next,
    "has_more": more,
    "retained_events": total,
    "retained_gaps": gaps,
    "session_count": sessions,
    "outbox_pending": pending,
    "lines": lines,
    "events": events,
  }
}
