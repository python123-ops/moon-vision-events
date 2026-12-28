///|
fn webhook_target(url : String) -> (String, String) raise @engine.VisionError {
  let scheme_length = if url.has_prefix("https://") { 8 } else { 7 }
  let tail = url[scheme_length:]
  guard tail.split("/").next() is Some(host) &&
    !host.is_empty() &&
    !host.contains("?") &&
    !host.contains("#") else {
    raise @engine.Invalid("invalid webhook authority")
  }
  let index = scheme_length + host.length()
  let origin = url[:index].to_owned()
  let target = url[index:].to_owned()
  (origin, if target.is_empty() { "/" } else { target })
}

///|
/// Honor delay-seconds only on rate limits and temporary outages. Other
/// forms (including dates) keep the usual event-specific backoff.
fn retry_after_seconds(code : Int32, value : String?) -> Int32 {
  guard (code == 429 || code == 503) && value is Some(header) else { return 0 }
  let mut seconds = 0
  for c in header.trim(chars=" \t") {
    guard '0' <= c && c <= '9' else { return 0 }
    // Saturate before reading another digit, even on oversized headers.
    seconds = (seconds * 10 + c.to_int() - '0'.to_int()).min(86_400)
  }
  seconds
}

///|
async fn Gateway::deliver(self : Gateway) -> Unit {
  for ;; {
    try {
      match self.store.claim() {
        Some(delivery) => {
          let (sent, retry_after_s) = @async.with_timeout(2_000, () => {
            let headers : Map[@http.CaseInsensitiveString, String] = Map([
              (CaseInsensitiveString("Content-Type"), "application/json"),
              (
                CaseInsensitiveString("Content-Length"),
                @utf8.encode(delivery.payload).length().to_string(),
              ),
              (CaseInsensitiveString("Idempotency-Key"), delivery.event_id),
            ])
            let (origin, target) = webhook_target(delivery.destination)
            let client = @http.Client(origin)
            defer client.close()
            let response = client.post(
              target,
              delivery.payload,
              extra_headers=headers,
            )
            let delay = retry_after_seconds(
              response.code,
              response.headers.get(@http.CaseInsensitiveString("Retry-After")),
            )
            (response.code >= 200 && response.code < 300, delay)
          }) catch {
            _ => (false, 0)
          }
          if sent {
            self.store.ack(delivery.event_id)
          } else {
            self.store.retry(delivery, retry_after_s~)
          }
          @async.pause()
        }
        None => @async.sleep(200)
      }
    } catch {
      error => {
        @stdio.stderr.write("outbox: \{error}\n")
        @async.sleep(1_000)
      }
    }
  }
}

///|
async fn Gateway::maintain(self : Gateway) -> Unit {
  let mut ticks = 0
  for ;; {
    @async.sleep(1_000)
    try {
      for camera in self.store.mark_idle(5_000L, "source_timeout") {
        if self.bundle.cameras.iter().any(c => c.id == camera) {
          self.runtime.reset_camera(camera)
        }
      }
      ticks += 1
      if ticks >= 60 {
        self.store.prune()
        ticks = 0
      }
    } catch {
      error => @stdio.stderr.write("maintenance: \{error}\n")
    }
  }
}

///|
fn Gateway::metrics(self : Gateway) -> String raise {
  let c = self.store.counts()
  let result = [
    "vision_frames_committed_total \{c.frames}",
    "vision_frames_duplicate_total \{self.duplicates}",
    "vision_requests_rejected_total \{self.rejected}",
    "vision_events_retained \{c.events}",
    "vision_gaps_retained \{c.gaps}",
    "vision_outbox_pending \{c.pending}",
    "vision_outbox_throttled \{self.store.throttled_count()}",
    "vision_outbox_deliveries_total \{c.deliveries}",
    "vision_outbox_failures_total \{c.delivery_failures}",
    "vision_sqlite_pages \{c.sqlite_pages}",
    "vision_sqlite_free_pages \{c.sqlite_free_pages}",
  ]
  for source in self.store.sources() {
    if source is { "camera_id": String(camera), "online": online, .. } {
      result.push(
        "vision_source_online{camera=\"\{camera}\"} \{if online is true { 1 } else { 0 }}",
      )
    }
  }
  result.join("\n") + "\n"
}
