///|
/// The counter measures individual observations after score filtering.
/// A camera without a rule cannot reject a box. A complete recording can
/// contain no more than the input protocol's 128 observations per frame.
fn validate_width(source : Json, frames : Int32) -> Unit raise {
  guard source is Object(fields) else { raise @engine.Invalid("invalid audit") }
  if !fields.contains("width_filters") && !fields.contains("width_rejected") {
    return
  }
  guard source
    is {
      "width_filters": Object(filters),
      "width_rejected": Object(counts),
      ..
    } &&
    filters.length() == 2 &&
    counts.length() == 2 else {
    raise @engine.Invalid("incomplete camera width evidence")
  }
  for side in ["baseline", "candidate"] {
    guard filters.get(side) is Some(policy) &&
      counts.get(side) is Some(String(value)) else {
      raise @engine.Invalid("expected both width filters and counts")
    }
    let count : Int64 = @json.from_json(counts[side])
    guard count >= 0L &&
      count <= frames.to_int64() * 128L &&
      count.to_string() == value else {
      raise @engine.Invalid("invalid width rejection count")
    }
    match policy {
      Null =>
        if count != 0L {
          raise @engine.Invalid("width rejections on an unfiltered camera")
        }
      _ => {
        let rule : @engine.WidthFilter = @json.from_json(policy)
        rule.validate()
      }
    }
  }
}
