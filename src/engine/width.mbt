///|
/// A camera-specific lower bound on apparent vehicle width. The threshold
/// grows linearly from zero at horizon_y to a fraction of the frame width
/// at the bottom. It applies to every class, line and region on this camera.
#derive(ToJson)
pub(all) struct WidthFilter {
  min_width_at_bottom : Double
  horizon_y : Double
}

///|
pub extend WidthFilter with ToJson::{to_json}

///|
pub impl FromJson for WidthFilter with fn from_json(value, path) {
  guard value is Object(fields) &&
    fields.length() == 2 &&
    value
    is {
      "min_width_at_bottom": Number(minimum, ..),
      "horizon_y": Number(horizon, ..),
      ..
    } else {
    raise @json.JsonDecodeError(
      (path, "expected min_width_at_bottom and horizon_y"),
    )
  }
  { min_width_at_bottom: minimum, horizon_y: horizon, }
}

///|
pub extend WidthFilter with FromJson::{from_json}

///|
pub fn WidthFilter::validate(self : WidthFilter) -> Unit raise VisionError {
  guard self.min_width_at_bottom > 0.0 &&
    self.min_width_at_bottom <= 1.0 &&
    self.horizon_y >= 0.0 &&
    self.horizon_y < 1.0 else {
    raise Invalid(
      "width_filter needs min_width_at_bottom in (0,1] and horizon_y in [0,1)",
    )
  }
}

///|
/// Inputs are measured in pixels. Keep equality and points at or above
/// the horizon. All boxes, even rejected ones, have already been validated.
fn WidthFilter::accepts(
  self : WidthFilter,
  width : Int32,
  height : Int32,
  box_width : Double,
  bottom : Double,
) -> Bool {
  let depth = bottom / height.to_double() - self.horizon_y
  // Compare fractions with a small allowance for rounded pixel coordinates.
  depth <= 0.0 ||
  box_width / width.to_double() + 1.0e-12 >=
  self.min_width_at_bottom * depth / (1.0 - self.horizon_y)
}
