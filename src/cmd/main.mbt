///|
async fn read_text(path : String, maximum : Int64) -> String {
  let input = @fs.open(path, mode=ReadOnly)
  defer input.close()
  let length = input.size()
  guard length >= 0L && length <= maximum else {
    raise @engine.Invalid("file exceeds configured length limit")
  }
  @utf8.decode(input.read_exactly(length.to_int())[:])
}

///|
async fn load_bundle(path : String) -> @engine.Bundle {
  @engine.parse_bundle(read_text(path, 524_288L))
}

///|
async fn write_line(value : Json) -> Unit {
  @stdio.stdout.write(value.stringify() + "\n")
}

///|
fn optional_argument(args : ArrayView[String], index : Int32) -> String? {
  match args.get(index) {
    Some("-") | None => None
    Some(value) => Some(value)
  }
}

///|
async fn audit_batch(
  paths : ArrayView[String],
  bundles? : (@engine.Bundle, @engine.Bundle),
  max_p95_ms? : Int32,
) -> Int32 {
  guard paths.length() > 0 && paths.length() <= 256 else {
    raise @engine.Invalid("expected 1 to 256 camera audits")
  }
  let reports = []
  let mut remaining = 134_217_728L
  for path in paths {
    let text = read_text(path, remaining)
    remaining -= @utf8.encode(text).length().to_int64()
    reports.push(text)
  }
  let report = match bundles {
    None => @report.summarize(reports)
    Some((base, candidate)) =>
      @report.check_rollout(base, candidate, reports, max_p95_ms?)
  }
  write_line(report)
  if report is { "passed": true, .. } {
    0
  } else {
    3
  }
}

///|
async fn run(args : ArrayView[String]) -> Int32 {
  match args {
    ["serve", bundle_path, db, .. rest] if rest.length() <= 3 => {
      let listen = optional_argument(rest, 0).unwrap_or("127.0.0.1:8787")
      let webhook = optional_argument(rest, 1)
      if webhook is Some(url) &&
        !url.has_prefix("http://") &&
        !url.has_prefix("https://") {
        raise @engine.Invalid("webhook must use HTTP or HTTPS")
      }
      if webhook is Some(url) {
        ignore(webhook_target(url))
      }
      let page = match optional_argument(rest, 2) {
        Some(path) => Some(read_text(path, 262_144L))
        None => None
      }
      serve(load_bundle(bundle_path), db, listen, webhook, page)
      0
    }
    ["replay", bundle, source] => {
      ignore(replay(load_bundle(bundle), source, true))
      0
    }
    ["score", bundle, source, truth, .. rest] if rest.length() <= 1 =>
      score(load_bundle(bundle), source, truth, rest.get(0))
    ["compare", baseline, candidate, baseline_frames, candidate_frames, truth] if baseline_frames !=
      "-" &&
      candidate_frames != "-" =>
      compare(
        load_bundle(baseline),
        load_bundle(candidate),
        baseline_frames,
        candidate_frames,
        truth,
      )
    ["coverage", bundle, frames, labels] =>
      check_coverage(load_bundle(bundle), frames, labels)
    ["audit", baseline, candidate, frames, truth, occupancy, .. opts] if frames !=
      "-" &&
      (opts is [] || opts is ["--with-confirmations"]) =>
      audit(
        load_bundle(baseline),
        load_bundle(candidate),
        frames,
        truth,
        occupancy,
        confirmations=!opts.is_empty(),
      )
    ["calibrate", base, first, labels, second, check_labels] if first != "-" &&
      second != "-" =>
      calibrate(load_bundle(base), first, labels, second, check_labels)
    ["check-queue", base, proposed, first, labels, second, check_labels] if first !=
      "-" &&
      second != "-" =>
      calibrate(
        load_bundle(base),
        first,
        labels,
        second,
        check_labels,
        queue=load_bundle(proposed),
      )
    ["diagnose", labels, detections] => {
      write_line(
        @annotation.diagnose(
          read_text(labels, 33_554_432L),
          read_text(detections, 134_217_728L),
        ),
      )
      0
    }
    ["fit-width", source, .. rest] if rest.length() <= 1 =>
      fit_width(source, rest.get(0))
    ["review-misses", annotations, report] => {
      write_line(
        @report.review_misses(
          read_text(annotations, 33_554_432L),
          read_text(report, 134_217_728L),
        ),
      )
      0
    }
    ["review-line", source] => {
      write_line(@annotation.review_line(read_text(source, 33_554_432L)))
      0
    }
    ["annotate", source] => {
      write_line(@annotation.annotate(read_text(source, 33_554_432L)))
      0
    }
    ["check-rollout", "--max-p95-ms", value, base, candidate, .. paths] => {
      let limit = @string.parse_int(value, radix=10) catch {
        _ =>
          raise @engine.Invalid("expected a positive integer in milliseconds")
      }
      guard limit > 0 && value == limit.to_string() else {
        raise @engine.Invalid("expected a positive integer in milliseconds")
      }
      audit_batch(
        paths,
        bundles=(load_bundle(base), load_bundle(candidate)),
        max_p95_ms=limit,
      )
    }
    ["check-rollout", base, candidate, .. paths] =>
      audit_batch(paths, bundles=(load_bundle(base), load_bundle(candidate)))
    ["summarize", .. paths] => audit_batch(paths)
    ["bbox", annotations, detections] => {
      let dataset = @moondeteval.parse_coco_dataset(
        read_text(annotations, 134_217_728L),
      )
      let output = @moondeteval.parse_coco_detections(
        read_text(detections, 134_217_728L),
      )
      let report = @moondeteval.evaluate(dataset, output)
      write_line(report.to_json())
      0
    }
    ["--version"] => {
      @stdio.stdout.write("moon-vision-events 0.4.0-rc.6\n")
      0
    }
    _ => {
      let usage =
        #|moon-vision-events 0.4.0-rc.6
        #|  serve BUNDLE DB [LISTEN [WEBHOOK_OR_DASH [REVIEW_HTML]]]
        #|  replay BUNDLE DETECTIONS_OR_DASH
        #|  score BUNDLE DETECTIONS_OR_DASH TRUTH_JSON [OCCUPANCY_JSON]
        #|  compare BASE_BUNDLE CANDIDATE_BUNDLE BASE_NDJSON CANDIDATE_NDJSON TRUTH_JSON
        #|  coverage BUNDLE DETECTIONS_OR_DASH OCCUPANCY_JSON
        #|  audit BASE_BUNDLE CANDIDATE_BUNDLE DETECTIONS TRUTH_JSON_OR_--no-crossings OCCUPANCY_JSON [--with-confirmations]
        #|  calibrate BUNDLE FRAMES LABELS CHECK_FRAMES CHECK_LABELS
        #|  check-queue BASE PROPOSED FRAMES LABELS CHECK_FRAMES CHECK_LABELS
        #|  fit-width TRACKS_JSON [BASE_BUNDLE]
        #|  review-misses TRACKS_JSON AUDIT_JSON
        #|  review-line TRACKS_JSON
        #|  annotate TRACKS_JSON
        #|  diagnose TRACKS_JSON DETECTIONS_NDJSON
        #|  summarize AUDIT_JSON [AUDIT_JSON ...]
        #|  check-rollout [--max-p95-ms N] BASE_BUNDLE CANDIDATE_BUNDLE AUDIT_JSON [AUDIT_JSON ...]
        #|  bbox COCO_ANNOTATIONS COCO_PREDICTIONS
        #|
      @stdio.stderr.write(usage)
      if args is ["--help"] {
        0
      } else {
        2
      }
    }
  }
}

///|
async fn main {
  let args = @env.args()
  let status = run(args[1:]) catch {
    error => {
      let detail = match error {
        @engine.Invalid(message) => message
        other => "\{other}"
      }
      @stdio.stderr.write("moon-vision-events: \{detail}\n")
      2
    }
  }
  if status != 0 {
    @env.exit(status)
  }
}
