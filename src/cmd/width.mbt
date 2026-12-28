///|
/// Only the annotated camera may change. The model, geometry, timing
/// and all region policies stay fixed for the subsequent paired audit.
fn width_candidate(
  base : @engine.Bundle,
  report : Json,
) -> @engine.Bundle raise {
  guard base.schema_version >= 12 &&
    report
    is {
      "kind": "camera.width_fit",
      "reason": "ready_for_audit",
      "camera_id": String(id),
      "line": [Number(x0, ..), Number(y, ..), Number(x1, ..)],
      "width_filter": filter,
      ..
    } else {
    raise @engine.Invalid(
      "width fit requires a valid proposal and a schema 12–17 baseline",
    )
  }
  let camera = @report.audit_camera(base, id)
  let left = [x0, y]
  let right = [x1, y]
  guard camera.lines
    .iter()
    .any(line => {
      (line.start == left && line.end == right) ||
      (line.start == right && line.end == left)
    }) else {
    raise @engine.Invalid("width fit line does not match the labelled camera")
  }
  let policy : @engine.WidthFilter = @json.from_json(filter)
  let cameras = base.cameras.map(item => {
    if item.id == id {
      { ..item, width_filter: Some(policy), }
    } else {
      item
    }
  })
  let next = { ..base, schema_version: base.schema_version.max(13), cameras, }
  @engine.parse_bundle(next.to_json().stringify())
}

///|
fn camera_width(bundle : @engine.Bundle, id : String) -> Json raise {
  let camera = @report.audit_camera(bundle, id)
  camera.width_filter.map(rule => rule.to_json()).unwrap_or(Json::null())
}

///|
async fn fit_width(source : String, baseline : String?) -> Int32 {
  let result = @annotation.fit_width(read_text(source, 33_554_432L))
  if baseline is Some(path) {
    let base = load_bundle(path)
    if result is { "width_filter": Null, .. } {
      @stdio.stderr.write(
        "insufficient width evidence, no candidate generated\n",
      )
      return 3
    }
    write_line(width_candidate(base, result).to_json())
  } else {
    write_line(result)
  }
  if result is { "width_filter": Null, .. } {
    3
  } else {
    0
  }
}
