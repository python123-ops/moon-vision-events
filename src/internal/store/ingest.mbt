///|
pub(all) enum Admission {
  Accepted
  Duplicate
  Conflict
  Retired
}

///|
pub fn Store::admit(
  self : Store,
  frame : @engine.DetectionFrame,
  digest : String,
) -> Admission raise {
  let stmt = self.statement(
    (
      #|SELECT s.seq, s.digest, a.session FROM sessions s
      #|JOIN sources a ON a.camera = s.camera
      #|WHERE s.camera = ? AND s.session = ?
    ),
    [Text(frame.camera_id), Text(frame.session_id)],
  )
  defer stmt.finalize()
  if !stmt.step() {
    return Accepted
  }
  let previous : Int64 = stmt.column(index=0)
  let session : String = stmt.column(index=2)
  if session != frame.session_id {
    return Retired
  }
  if frame.seq.to_int64() == previous {
    let previous_digest : String = stmt.column(index=1)
    if previous_digest != digest {
      return Conflict
    }
  }
  if frame.seq.to_int64() <= previous {
    Duplicate
  } else {
    Accepted
  }
}

///|
pub fn Store::save_frame(
  self : Store,
  frame : @engine.DetectionFrame,
  digest : String,
  result : @engine.FrameResult,
  webhook : String?,
) -> Unit raise {
  self.transaction(() => {
    if webhook is Some(_) &&
      result.events.length() > 0 &&
      self.pending_count() + result.events.length().to_int64() > 10_000L {
      raise Capacity
    }
    self.exec(
      (
        #|INSERT INTO sessions(camera, session, seq, pts_us, digest, updated_s)
        #|VALUES (?, ?, ?, ?, ?, unixepoch())
        #|ON CONFLICT(camera, session) DO UPDATE SET
        #|seq=excluded.seq, pts_us=excluded.pts_us, digest=excluded.digest, updated_s=excluded.updated_s
      ),
      args=[
        Text(frame.camera_id),
        Text(frame.session_id),
        Integer(frame.seq.to_int64()),
        Integer(frame.pts_us),
        Text(digest),
      ],
    )
    self.exec(
      (
        #|INSERT INTO sources(camera, session, online, updated_ms) VALUES (?, ?, 1, unixepoch('subsec') * 1000)
        #|ON CONFLICT(camera) DO UPDATE SET session=excluded.session, online=1, updated_ms=excluded.updated_ms
      ),
      args=[Text(frame.camera_id), Text(frame.session_id)],
    )
    for event in result.events {
      self.exec(
        "INSERT OR IGNORE INTO events(id,camera,payload) VALUES (?,?,?)",
        args=[
          Text(event.event_id),
          Text(event.camera_id),
          Text(ToJson::to_json(event).stringify()),
        ],
      )
      if self.db.changes() == 1L && webhook is Some(destination) {
        self.exec("INSERT INTO outbox(event_id, destination) VALUES (?, ?)", args=[
          Text(event.event_id),
          Text(destination),
        ])
      }
    }
    for slice in result.occupancy {
      self.save_occupancy(slice)
    }
    if result.gap is Some(gap) {
      self.save_gap(gap)
    }
    self.increase("frames")
  })
}

///|
fn Store::save_occupancy(self : Store, slice : @engine.Occupancy) -> Unit raise {
  self.exec(
    (
      #|INSERT INTO occupancy(
      #|  bundle, camera, session, segment, region, window, window_us,
      #|  observed, occupied, vehicle_us, peak, updated_s
      #|) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, unixepoch())
      #|ON CONFLICT(bundle,camera,session,segment,region,window) DO UPDATE SET
      #|  observed=observed+excluded.observed, occupied=occupied+excluded.occupied,
      #|  vehicle_us=vehicle_us+excluded.vehicle_us, peak=max(peak,excluded.peak),
      #|  updated_s=excluded.updated_s
    ),
    args=[
      Text(slice.bundle_id),
      Text(slice.camera_id),
      Text(slice.session_id),
      Integer(slice.segment_first_seq.to_int64()),
      Integer(slice.region_id.to_int64()),
      Integer(slice.window_start_us),
      Integer(slice.window_us),
      Integer(slice.observed_us),
      Integer(slice.occupied_us),
      Integer(slice.vehicle_us),
      Integer(slice.peak.to_int64()),
    ],
  )
}

///|
fn Store::save_gap(self : Store, gap : @engine.CoverageGap) -> Unit raise {
  self.exec("INSERT INTO gaps(payload) VALUES (?)", args=[
    Text(ToJson::to_json(gap).stringify()),
  ])
}

///|
fn Store::interrupt_online(
  self : Store,
  filter : String?,
  reason : String,
  age_ms : Int64,
) -> Array[String] raise {
  let affected : Array[@engine.CoverageGap] = []
  let stmt = self.statement(
    (
      #|SELECT a.camera, a.session, s.seq, s.pts_us FROM sources a
      #|JOIN sessions s ON a.camera=s.camera AND a.session=s.session
      #|WHERE a.online=1 AND (? = 0 OR a.updated_ms <= unixepoch('subsec')*1000 - ?)
      #|AND (? IS NULL OR a.camera = ?)
    ),
    [
      Integer(age_ms),
      Integer(age_ms),
      filter.map(value => @sqlite3.Text(value)).unwrap_or(Null),
      filter.map(value => @sqlite3.Text(value)).unwrap_or(Null),
    ],
  )
  {
    defer stmt.finalize()
    while stmt.step() {
      let seq : Int64 = stmt.column(index=2)
      affected.push({
        camera_id: stmt.column(index=0),
        session_id: stmt.column(index=1),
        reason,
        after_seq: seq.to_int(),
        after_pts_us: stmt.column(index=3),
      })
    }
  }
  for gap in affected {
    self.save_gap(gap)
    self.exec("UPDATE sources SET online=0 WHERE camera = ?", args=[
      Text(gap.camera_id),
    ])
  }
  affected.map(gap => gap.camera_id)
}

///|
pub fn Store::mark_idle(
  self : Store,
  age_ms : Int64,
  reason : String,
) -> Array[String] raise {
  self.transaction(() => self.interrupt_online(None, reason, age_ms))
}

///|
pub fn Store::mark_gap(self : Store, gap : @engine.Gap) -> Bool raise {
  self.transaction(() => {
    let stmt = self.statement(
      "SELECT session FROM sources WHERE camera=? AND online=1",
      [Text(gap.camera_id)],
    )
    let current : String? = {
      defer stmt.finalize()
      if stmt.step() {
        Some(stmt.column(index=0))
      } else {
        None
      }
    }
    if current == Some(gap.session_id) {
      self.interrupt_online(Some(gap.camera_id), gap.reason, 0L).length() == 1
    } else {
      false
    }
  })
}

///|
pub fn Store::mark_failed(self : Store, camera_id : String) -> Unit raise {
  self.transaction(() => {
    ignore(self.interrupt_online(Some(camera_id), "storage_error", 0L))
  })
}
