///|
pub(all) suberror InputError {
  TooDeep
}

///|
/// Limit nesting before allocating a tree. The core JSON parser switches to
/// iterative parsing at its recursion threshold and accepts deeper documents.
/// Leave escape validation, mismatched delimiters and duplicate keys to it.
pub fn parse(text : String, limit : Int32) -> Json raise {
  let mut depth = 0
  let mut quoted = false
  let mut escaped = false
  for c in text {
    if escaped {
      escaped = false
    } else if c == '"' {
      quoted = !quoted
    } else if quoted {
      escaped = c == '\\'
    } else if c == '[' || c == '{' {
      depth += 1
      if depth > limit {
        raise TooDeep
      }
    } else if c == ']' || c == '}' {
      depth -= 1
    }
  }
  @json.parse(text, reject_duplicate_keys=true)
}
