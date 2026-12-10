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
async fn Gateway::deliver(self : Gateway) -> Unit {
  for ;; {
    try {
      match self.store.claim() {
        Some(delivery) => {
          let sent = @async.with_timeout(2_000, () => {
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
            response.code >= 200 && response.code < 300
          }) catch {
            error => {
              if @async.is_cancellation_error(error) {
                raise error
              }
              false
            }
          }
          if sent {
            self.store.ack(delivery.event_id)
          } else {
            self.store.retry(delivery)
          }
          @async.pause()
        }
        None => @async.sleep(200)
      }
    } catch {
      error => {
        if @async.is_cancellation_error(error) {
          raise error
        }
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
      error => {
        if @async.is_cancellation_error(error) {
          raise error
        }
        @stdio.stderr.write("maintenance: \{error}\n")
      }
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
