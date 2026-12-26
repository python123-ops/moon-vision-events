///|
priv struct Gateway {
  runtime : @engine.Engine
  bundle : @engine.Bundle
  store : @store.Store
  webhook : String?
  page : String?
  token : String?
  failed : Map[String, Unit]
  mut rejected : Int64
  mut duplicates : Int64
}

///|
priv suberror HttpError {
  ClientError(Int32, String)
}

///|
async fn serve(
  bundle : @engine.Bundle,
  db_path : String,
  listen : String,
  webhook : String?,
  page : String?,
) -> Unit {
  let lock = @fs.open(
    "\{db_path}.lock",
    mode=ReadWrite,
    create_mode=OpenOrCreate,
  )
  defer lock.close()
  guard lock.try_lock(Exclusive) else {
    raise @engine.Invalid("another gateway is using this database")
  }
  let store = @store.Store::open(db_path)
  defer (store.close() catch { _ => () })
  store.register_bundle(bundle)
  ignore(store.mark_idle(0L, "gateway_restart"))
  let gateway = {
    runtime: @engine.Engine::new(bundle),
    bundle,
    store,
    webhook,
    page,
    token: @env.get_env_var("MOON_VISION_TOKEN"),
    failed: Map([]),
    rejected: 0L,
    duplicates: 0L,
  }
  let server = @http.Server(@socket.Addr::parse(listen), reuse_addr=true)
  defer server.close()
  @stdio.stderr.write("moon-vision-events listening at \{server.addr}\n")
  @async.with_task_group(group => {
    group.spawn_bg(() => gateway.deliver(), no_wait=true)
    group.spawn_bg(() => gateway.maintain(), no_wait=true)
    server.run_forever(
      (request, reader, connection) => {
        gateway.request(request, reader, connection)
      },
      allow_failure=true,
      max_connections=24,
    )
  })
}

///|
async fn Gateway::request(
  self : Gateway,
  request : @http.Request,
  body : &@io.Reader,
  connection : @http.ServerConnection,
) -> Unit {
  let path = request.path.split("?").to_array()
  let route = path[0].to_owned()
  let query = if path.length() == 2 { path[1].to_owned() } else { "" }
  let (status, reason, content_type, response) = try {
    guard path.length() <= 2 else { raise ClientError(400, "invalid query") }
    match (request.meth, route) {
      (Get, "/") =>
        match self.page {
          Some(page) => (200, "OK", "text/html; charset=utf-8", page)
          None =>
            json_response(404, { "error": "review page was not configured" })
        }
      (Get, "/healthz") => {
        let sources = self.store.sources()
        json_response(200, {
          "status": "ready",
          "bundle_id": self.bundle.id(),
          "sources": sources,
          "outbox_pending": self.store.pending_count(),
        })
      }
      (Get, "/metrics") =>
        (200, "OK", "text/plain; version=0.0.4", self.metrics())
      (Get, "/v1/session") => {
        let filters = read_query(query, summary=true)
        guard filters.camera is Some(camera) && filters.session is Some(session) else {
          raise ClientError(400, "camera and session are required")
        }
        match self.store.session_summary(camera, session) {
          Some(value) => json_response(200, value)
          None => json_response(404, { "error": "unknown camera or session" })
        }
      }
      (Get, "/v1/shift") => {
        let filters = read_shift_query(query)
        json_response(
          200,
          self.store.shift(
            filters.camera,
            filters.from_s,
            filters.to_s,
            after=filters.after,
            until?=filters.until,
            limit=filters.limit,
          ),
        )
      }
      (Get, "/v1/events") => {
        let filters = read_query(query)
        json_response(
          200,
          self.store.events(
            filters.after,
            filters.camera,
            filters.limit,
            session?=filters.session,
          ),
        )
      }
      (Get, "/v1/gaps") => {
        let filters = read_query(query)
        json_response(
          200,
          self.store.gaps(
            filters.after,
            filters.limit,
            camera?=filters.camera,
            session?=filters.session,
          ),
        )
      }
      (Get, "/v1/occupancy") => {
        let filters = read_query(query)
        guard filters.after == 0L else {
          raise ClientError(400, "occupancy does not support cursor pagination")
        }
        json_response(
          200,
          self.store.occupancy(
            filters.camera,
            filters.limit,
            session?=filters.session,
          ),
        )
      }
      (Get, "/v1/bundle") =>
        match self.store.bundle(query) {
          Some(bundle) => json_response(200, bundle)
          None => json_response(404, { "error": "unknown bundle" })
        }
      (Post, "/v1/frames") => {
        let input = read_ingest(request, body, self.token)
        json_response(200, self.ingest(input))
      }
      _ => json_response(404, { "error": "route not found" })
    }
  } catch {
    ClientError(code, message) => {
      self.rejected += 1L
      json_response(code, { "error": message })
    }
    @engine.Invalid(message) => {
      self.rejected += 1L
      json_response(422, { "error": message })
    }
    @store.Capacity => {
      self.rejected += 1L
      json_response(503, { "error": "event outbox quota is full" })
    }
    error => {
      if @async.is_cancellation_error(error) {
        raise error
      }
      @stdio.stderr.write("request failed: \{error}\n")
      self.rejected += 1L
      json_response(503, { "error": "gateway processing failed" })
    }
  }
  let headers : Map[@http.CaseInsensitiveString, String] = Map([
    (CaseInsensitiveString("Content-Type"), content_type),
    (CaseInsensitiveString("Cache-Control"), "no-store"),
    (CaseInsensitiveString("X-Content-Type-Options"), "nosniff"),
    (CaseInsensitiveString("Connection"), "close"),
  ])
  connection.send_response(status, reason, extra_headers=headers)
  connection.write(response)
  connection.end_response()
}

///|
fn json_response(code : Int32, value : Json) -> (Int32, String, String, String) {
  let reason = match code {
    200 => "OK"
    400 => "Bad Request"
    401 => "Unauthorized"
    403 => "Forbidden"
    404 => "Not Found"
    409 => "Conflict"
    413 => "Payload Too Large"
    415 => "Unsupported Media Type"
    422 => "Unprocessable Content"
    _ => "Service Unavailable"
  }
  (code, reason, "application/json; charset=utf-8", value.stringify())
}

///|
async fn read_ingest(
  request : @http.Request,
  body : &@io.Reader,
  token : String?,
) -> @engine.Input {
  if request.headers.contains(@http.CaseInsensitiveString("Origin")) {
    raise ClientError(403, "frame ingress requires a non-browser client")
  }
  if token is Some(token) &&
    request.headers.get(@http.CaseInsensitiveString("Authorization")) !=
    Some("Bearer \{token}") {
    raise ClientError(401, "invalid ingress token")
  }
  guard request.headers.get(@http.CaseInsensitiveString("Content-Type"))
    is Some(media) &&
    media.split(";").next() is Some(primary) &&
    primary == "application/json" else {
    raise ClientError(415, "expected application/json")
  }
  guard request.headers.get(@http.CaseInsensitiveString("Content-Length"))
    is Some(text) &&
    !request.headers.contains(@http.CaseInsensitiveString("Transfer-Encoding")) else {
    raise ClientError(400, "a fixed Content-Length is required")
  }
  let length = @string.parse_int(text) catch {
    _ => raise ClientError(400, "invalid Content-Length")
  }
  guard 0 < length && length <= 32_768 else {
    raise ClientError(413, "frame body exceeds 32768 bytes or is empty")
  }
  let raw = @async.with_timeout(3_000, () => body.read_exactly(length)) catch {
    _ => raise ClientError(400, "incomplete frame body")
  }
  @engine.parse_input(@utf8.decode(raw[:])) catch {
    @engine.Invalid(message) => raise ClientError(422, message)
    _ => raise ClientError(400, "invalid JSON or frame fields")
  }
}

///|
fn Gateway::ingest(self : Gateway, input : @engine.Input) -> Json raise {
  match input {
    Discontinuity(gap) => {
      let recorded = self.store.mark_gap(gap)
      if recorded {
        ignore(self.runtime.interrupt(gap))
      }
      { "status": if recorded { "gap" } else { "ignored" } }
    }
    Frame(frame) => {
      let digest = @engine.sha256_text(ToJson::to_json(frame).stringify())
      match self.store.admit(frame, digest) {
        Conflict =>
          raise ClientError(409, "frame sequence already has different content")
        Retired => raise ClientError(409, "frame belongs to a retired session")
        Duplicate => {
          self.duplicates += 1L
          { "status": "duplicate", "seq": frame.seq }
        }
        Accepted => {
          if self.failed.contains(frame.camera_id) {
            self.store.mark_failed(frame.camera_id)
            self.failed.remove(frame.camera_id)
          }
          let result = self.runtime.apply(frame)
          errdefer {
            self.runtime.reset_camera(frame.camera_id) catch {
              _ => ()
            }
            self.failed[frame.camera_id] = ()
          }
          self.store.save_frame(frame, digest, result, self.webhook)
          {
            "status": "accepted",
            "seq": frame.seq,
            "events": result.events.length(),
          }
        }
      }
    }
  }
}

///|
priv struct Query {
  after : Int64
  camera : String?
  session : String?
  limit : Int32
}

///|
fn query_parameters(raw : String) -> Map[String, StringView] raise HttpError {
  let params : Map[String, StringView] = Map([])
  if raw != "" {
    for parameter in raw.split("&") {
      guard parameter.split("=").to_array() is [name, value] else {
        raise ClientError(400, "invalid query parameter")
      }
      let name = name.to_owned()
      guard !params.contains(name) else {
        raise ClientError(400, "duplicate query parameter")
      }
      params[name] = value
    }
  }
  params
}

///|
fn read_query(raw : String, summary~ : Bool = false) -> Query raise HttpError {
  let mut after = 0L
  let mut camera = None
  let mut session = None
  let mut limit = 100
  for name, value in query_parameters(raw) {
    match name {
      "after" if !summary =>
        after = @string.parse_int64(value) catch {
          _ => raise ClientError(400, "invalid cursor")
        }
      "limit" if !summary =>
        limit = @string.parse_int(value) catch {
          _ => raise ClientError(400, "invalid limit")
        }
      "camera" if @engine.identifier(value.to_owned()) =>
        camera = Some(value.to_owned())
      "session" if @engine.identifier(value.to_owned()) =>
        session = Some(value.to_owned())
      _ => raise ClientError(400, "unknown or invalid query parameter")
    }
  }
  guard after >= 0L && limit >= 1 && limit <= 500 else {
    raise ClientError(
      400, "cursor must be nonnegative and limit between 1 and 500",
    )
  }
  guard session is None || camera is Some(_) else {
    raise ClientError(400, "session filter requires camera")
  }
  { after, camera, session, limit, }
}

///|
priv struct ShiftQuery {
  camera : String
  from_s : Int64
  to_s : Int64
  after : Int64
  until : Int64?
  limit : Int32
}

///|
fn shift_integer(name : String, value : StringView) -> Int64 raise HttpError {
  guard value.length() > 0 && value.iter().all(c => '0' <= c && c <= '9') else {
    raise ClientError(400, "\{name} must be a nonnegative decimal integer")
  }
  @string.parse_int64(value, base=10) catch {
    _ => raise ClientError(400, "\{name} exceeds the 64-bit integer range")
  }
}

///|
fn read_shift_query(raw : String) -> ShiftQuery raise HttpError {
  let mut camera = None
  let mut from_s = None
  let mut to_s = None
  let mut after = 0L
  let mut until = None
  let mut limit = 100L
  for name, value in query_parameters(raw) {
    match name {
      "camera" if @engine.identifier(value.to_owned()) =>
        camera = Some(value.to_owned())
      "from_s" => from_s = Some(shift_integer(name, value))
      "to_s" => to_s = Some(shift_integer(name, value))
      "after" => after = shift_integer(name, value)
      "until" => until = Some(shift_integer(name, value))
      "limit" => limit = shift_integer(name, value)
      _ => raise ClientError(400, "unknown or invalid query parameter")
    }
  }
  guard camera is Some(camera) && from_s is Some(from_s) && to_s is Some(to_s) else {
    raise ClientError(400, "camera, from_s and to_s are required")
  }
  guard from_s < to_s else {
    raise ClientError(400, "from_s must be earlier than to_s")
  }
  guard limit >= 1L && limit <= 500L else {
    raise ClientError(400, "limit must be between 1 and 500")
  }
  if until is Some(end) && after > end {
    raise ClientError(400, "after must not exceed until")
  }
  { camera, from_s, to_s, after, until, limit: limit.to_int(), }
}
