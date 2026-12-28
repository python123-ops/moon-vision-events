///|
pub struct Store {
  db : @sqlite3.Connection
}

///|
pub(all) suberror StoreError {
  Capacity
  UnsupportedSchema(Int64)
}

///|
pub fn Store::open(path : String) -> Store raise {
  let db = @sqlite3.Connection::open(path)
  let store = { db, }
  errdefer (db.close() catch { _ => () })
  store.prepare_schema()
  store
}

///|
pub fn Store::close(self : Store) -> Unit raise {
  self.db.close()
}

///|
fn Store::statement(
  self : Store,
  sql : String,
  args : ArrayView[@sqlite3.Value],
) -> @sqlite3.Statement raise {
  let stmt = self.db.prepare(sql)
  errdefer (stmt.finalize() catch { _ => () })
  for index, arg in args {
    stmt.bind(index=index + 1, arg)
  }
  stmt
}

///|
fn Store::exec(
  self : Store,
  sql : String,
  args~ : ArrayView[@sqlite3.Value] = [],
) -> Unit raise {
  let stmt = self.statement(sql, args)
  defer stmt.finalize()
  while stmt.step() {
    ()
  }
}

///|
fn Store::scalar(self : Store, sql : String) -> Int64 raise {
  let stmt = self.statement(sql, [])
  defer stmt.finalize()
  if stmt.step() {
    stmt.column(index=0)
  } else {
    0L
  }
}

///|
fn[T] Store::transaction(self : Store, action : () -> T raise) -> T raise {
  self.exec("BEGIN IMMEDIATE")
  errdefer (self.exec("ROLLBACK") catch { _ => () })
  let result = action()
  self.exec("COMMIT")
  result
}

///|
fn Store::prepare_schema(self : Store) -> Unit raise {
  self.exec("PRAGMA busy_timeout = 1500")
  self.exec("PRAGMA foreign_keys = ON")
  self.exec("PRAGMA journal_mode = WAL")
  self.exec("PRAGMA synchronous = FULL")
  self.exec("PRAGMA wal_autocheckpoint = 256")
  self.exec("PRAGMA journal_size_limit = 4194304")
  self.exec("PRAGMA max_page_count = 131072")
  let version = self.scalar("PRAGMA user_version")
  guard version == 0L || version == 1L else { raise UnsupportedSchema(version) }
  if version == 0L {
    self.transaction(() => {
      for
        sql in [
          (
            #|CREATE TABLE bundles (
            #|  id TEXT PRIMARY KEY, config TEXT NOT NULL
            #|)
          ),
          (
            #|CREATE TABLE sessions (
            #|  camera TEXT NOT NULL, session TEXT NOT NULL,
            #|  seq INTEGER NOT NULL, pts_us INTEGER NOT NULL, digest TEXT NOT NULL,
            #|  updated_s INTEGER NOT NULL, PRIMARY KEY(camera, session)
            #|) WITHOUT ROWID
          ),
          (
            #|CREATE TABLE sources (
            #|  camera TEXT PRIMARY KEY, session TEXT NOT NULL,
            #|  online INTEGER NOT NULL, updated_ms INTEGER NOT NULL
            #|)
          ),
          (
            #|CREATE TABLE events (
            #|  cursor INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
            #|  camera TEXT NOT NULL, payload TEXT NOT NULL,
            #|  created_s INTEGER NOT NULL DEFAULT (unixepoch())
            #|)
          ),
          "CREATE INDEX events_camera_cursor ON events(camera, cursor)",
          (
            #|CREATE TABLE outbox (
            #|  event_id TEXT PRIMARY KEY REFERENCES events(id),
            #|  destination TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
            #|  next_s INTEGER NOT NULL DEFAULT (unixepoch())
            #|)
          ),
          "CREATE INDEX outbox_due ON outbox(next_s, event_id)",
          (
            #|CREATE TABLE gaps (
            #|  cursor INTEGER PRIMARY KEY AUTOINCREMENT, payload TEXT NOT NULL,
            #|  created_s INTEGER NOT NULL DEFAULT (unixepoch())
            #|)
          ),
          (
            #|CREATE TABLE occupancy (
            #|  bundle TEXT NOT NULL, camera TEXT NOT NULL, session TEXT NOT NULL,
            #|  segment INTEGER NOT NULL, region INTEGER NOT NULL, window INTEGER NOT NULL,
            #|  window_us INTEGER NOT NULL, observed INTEGER NOT NULL,
            #|  occupied INTEGER NOT NULL, vehicle_us INTEGER NOT NULL, peak INTEGER NOT NULL,
            #|  updated_s INTEGER NOT NULL,
            #|  PRIMARY KEY(bundle, camera, session, segment, region, window)
            #|) WITHOUT ROWID
          ),
          "CREATE INDEX occupancy_camera_window ON occupancy(camera, window)",
          "CREATE TABLE counters (name TEXT PRIMARY KEY, value INTEGER NOT NULL)",
          "PRAGMA user_version = 1",
        ] {
        self.exec(sql)
      }
    })
  }
  // Existing version 1 databases keep their rows and cursor sequence.
  // Link each receiver hold to the event that requested it. No URL copy
  // survives the original outbox row or its acknowledgement.
  self.exec(
    (
      #|CREATE TABLE IF NOT EXISTS outbox_holds (
      #|  event_id TEXT PRIMARY KEY REFERENCES outbox(event_id) ON DELETE CASCADE,
      #|  until_ms INTEGER NOT NULL
      #|) WITHOUT ROWID
    ),
  )
  self.exec(
    "CREATE INDEX IF NOT EXISTS events_session_cursor ON events(camera,json_extract(payload,'$.session_id'),cursor)",
  )
  self.exec(
    "CREATE INDEX IF NOT EXISTS gaps_session_cursor ON gaps(json_extract(payload,'$.camera_id'),json_extract(payload,'$.session_id'),cursor)",
  )
  self.exec(
    "CREATE INDEX IF NOT EXISTS events_camera_created ON events(camera,created_s)",
  )
  self.exec(
    "CREATE INDEX IF NOT EXISTS gaps_camera_created ON gaps(json_extract(payload,'$.camera_id'),created_s)",
  )
  self.exec(
    "CREATE INDEX IF NOT EXISTS occupancy_session ON occupancy(camera,session,bundle,region,segment)",
  )
}

///|
pub fn Store::register_bundle(
  self : Store,
  bundle : @engine.Bundle,
) -> Unit raise {
  self.exec("INSERT OR IGNORE INTO bundles(id, config) VALUES (?, ?)", args=[
    Text(bundle.id()),
    Text(ToJson::to_json(bundle).stringify()),
  ])
}

///|
pub fn Store::bundle(self : Store, id : String) -> Json? raise {
  let statement = self.statement("SELECT config FROM bundles WHERE id = ?", [
    Text(id),
  ])
  defer statement.finalize()
  if statement.step() {
    let text : String = statement.column(index=0)
    Some(@json.parse(text))
  } else {
    None
  }
}

///|
fn Store::increase(self : Store, name : String) -> Unit raise {
  self.exec(
    "INSERT INTO counters(name, value) VALUES (?, 1) ON CONFLICT(name) DO UPDATE SET value = value + 1",
    args=[Text(name)],
  )
}
