///|
pub(all) suberror VisionError {
  Invalid(String)
}

///|
#derive(ToJson, FromJson)
pub(all) struct Detection {
  xyxy : Array[Double]
  score : Double
  class_id : Int32
}

///|
pub extend Detection with ToJson::{to_json}

///|
pub extend Detection with FromJson::{from_json}

///|
#derive(ToJson, FromJson)
pub(all) struct DetectionFrame {
  schema_version : Int32
  camera_id : String
  session_id : String
  seq : Int32
  pts_us : Int64
  width : Int32
  height : Int32
  model_sha256 : String
  detections : Array[Detection]
}

///|
pub extend DetectionFrame with ToJson::{to_json}

///|
pub extend DetectionFrame with FromJson::{from_json}

///|
#derive(ToJson, FromJson)
pub(all) struct Gap {
  schema_version : Int32
  camera_id : String
  session_id : String
  reason : String
}

///|
pub extend Gap with ToJson::{to_json}

///|
pub extend Gap with FromJson::{from_json}

///|
pub(all) enum Input {
  Frame(DetectionFrame)
  Discontinuity(Gap)
}

///|
#derive(ToJson, FromJson)
pub(all) struct LineRule {
  id : Int32
  start : Array[Double]
  end : Array[Double]
}

///|
pub extend LineRule with ToJson::{to_json}

///|
pub extend LineRule with FromJson::{from_json}

///|
/// Count a visible vehicle for hold_ms after its normalized bottom center moves
/// at least min_displacement from the last qualifying position.
#derive(ToJson)
pub(all) struct MotionRule {
  min_displacement : Double
  hold_ms : Int32
  zones_xyxy : Array[Array[Double]]?
}

///|
pub extend MotionRule with ToJson::{to_json}

///|
pub impl FromJson for MotionRule with fn from_json(value, path) {
  // A misspelled zone list would silently activate filtering on the entire ROI.
  guard value is Object(fields) &&
    value is { "min_displacement": distance, "hold_ms": Number(ms, ..), .. } &&
    fields.length() == (if fields.contains("zones_xyxy") { 3 } else { 2 }) &&
    1.0 <= ms &&
    ms <= 3_600_000.0 &&
    ms.to_int().to_double() == ms else {
    raise @json.JsonDecodeError(
      (
        path, "expected min_displacement, integer hold_ms (1..3600000) and optional zones_xyxy",
      ),
    )
  }
  let zones = match fields.get("zones_xyxy") {
    None => None
    Some(boxes) => Some(@json.from_json(boxes, path=path.add_key("zones_xyxy")))
  }
  {
    min_displacement: @json.from_json(
      distance,
      path=path.add_key("min_displacement"),
    ),
    hold_ms: ms.to_int(),
    zones_xyxy: zones,
  }
}

///|
pub extend MotionRule with FromJson::{from_json}

///|
#derive(ToJson, FromJson)
pub(all) struct RegionRule {
  id : Int32
  vertices : Array[Array[Double]]
  motion : MotionRule?
  queue : QueueRule?
}

///|
pub extend RegionRule with ToJson::{to_json}

///|
pub extend RegionRule with FromJson::{from_json}

///|
#derive(ToJson, FromJson)
pub(all) struct Camera {
  id : String
  lines : Array[LineRule]
  regions : Array[RegionRule]
  width_filter : WidthFilter?
}

///|
pub extend Camera with ToJson::{to_json}

///|
pub extend Camera with FromJson::{from_json}

///|
#derive(ToJson, FromJson)
pub(all) struct Bundle {
  schema_version : Int32
  model_sha256 : String
  minimum_score : Double
  stable_frames : Int32
  max_gap_us : Int64
  window_us : Int64
  cameras : Array[Camera]
}

///|
pub extend Bundle with ToJson::{to_json}

///|
pub extend Bundle with FromJson::{from_json}

///|
#derive(ToJson, FromJson)
pub(all) struct VisionEvent {
  schema_version : Int32
  event_id : String
  bundle_id : String
  model_sha256 : String
  camera_id : String
  session_id : String
  segment_first_seq : Int32
  kind : String
  rule_id : Int32
  direction : String
  pts_us : Int64
  raw_contact_us : Int64?
  confirmed_pts_us : Int64
  track_id : Int32
  evidence_from_seq : Int32
  evidence_to_seq : Int32
  frame_width : Int32
  frame_height : Int32
  xyxy : Array[Double]
}

///|
pub extend VisionEvent with ToJson::{to_json}

///|
pub extend VisionEvent with FromJson::{from_json}

///|
#derive(ToJson)
pub(all) struct CoverageGap {
  camera_id : String
  session_id : String
  reason : String
  after_seq : Int32
  after_pts_us : Int64
}

///|
pub extend CoverageGap with ToJson::{to_json}

///|
#derive(ToJson)
pub(all) struct Occupancy {
  bundle_id : String
  camera_id : String
  session_id : String
  segment_first_seq : Int32
  region_id : Int32
  window_start_us : Int64
  window_us : Int64
  observed_us : Int64
  occupied_us : Int64
  vehicle_us : Int64
  peak : Int32
}

///|
pub extend Occupancy with ToJson::{to_json}

///|
pub fn identifier(value : String) -> Bool {
  if value.length() == 0 || value.length() > 64 {
    return false
  }
  value
  .iter()
  .all(c => {
    ('a' <= c && c <= 'z') ||
    ('A' <= c && c <= 'Z') ||
    ('0' <= c && c <= '9') ||
    c == '_' ||
    c == '-'
  })
}

///|
pub fn sha256_text(value : String) -> String {
  @crypto.bytes_to_hex_string(@crypto.sha256(@utf8.encode(value)))
}

///|
fn is_sha256(value : String) -> Bool {
  value.length() == 64 &&
  value.iter().all(c => ('0' <= c && c <= '9') || ('a' <= c && c <= 'f'))
}

///|
pub fn Bundle::id(self : Bundle) -> String {
  let algorithm = match self.schema_version {
    1 => "moon-vision-events/0.1:mbmot/0.3.1"
    18 => "moon-vision-events/departure-v18:mbmot/0.3.1"
    17 => "moon-vision-events/settled-v17:mbmot/0.3.1"
    16 => "moon-vision-events/opening-v16:mbmot/0.3.1"
    15 => "moon-vision-events/edge-v15:mbmot/0.3.1"
    14 => "moon-vision-events/refine-v14:mbmot/0.3.1"
    13 => "moon-vision-events/width-v13:mbmot/0.3.1"
    12 => "moon-vision-events/passage-v12:mbmot/0.3.1"
    11 => "moon-vision-events/queue-v11:mbmot/0.3.1"
    9 => "moon-vision-events/occupancy-v9:mbmot/0.3.1"
    8 => "moon-vision-events/occupancy-v8:mbmot/0.3.1"
    7 => "moon-vision-events/line-v7:mbmot/0.3.1"
    6 => "moon-vision-events/line-v6:mbmot/0.3.1"
    5 => "moon-vision-events/line-v5:mbmot/0.3.1"
    4 => "moon-vision-events/occupancy-v4:mbmot/0.3.1"
    3 => "moon-vision-events/line-v3:mbmot/0.3.1"
    _ => "moon-vision-events/line-v2:mbmot/0.3.1"
  }
  sha256_text("\{algorithm}\n\{self.to_json().stringify()}")
}

///|
pub fn DetectionFrame::validate(
  self : DetectionFrame,
) -> Unit raise VisionError {
  guard self.schema_version == 1 &&
    identifier(self.camera_id) &&
    identifier(self.session_id) &&
    is_sha256(self.model_sha256) &&
    self.seq > 0 &&
    self.seq <= 2_000_000_000 &&
    self.pts_us >= 0L &&
    self.pts_us <= 9_000_000_000_000_000L &&
    self.width > 0 &&
    self.width <= 16384 &&
    self.height > 0 &&
    self.height <= 16384 &&
    self.detections.length() <= 128 else {
    raise Invalid("invalid DetectionFrame v1 envelope or more than 128 boxes")
  }
  for detection in self.detections {
    guard detection.xyxy is [x1, y1, x2, y2] &&
      0.0 <= x1 &&
      x1 < x2 &&
      x2 <= self.width.to_double() &&
      0.0 <= y1 &&
      y1 < y2 &&
      y2 <= self.height.to_double() &&
      0.0 <= detection.score &&
      detection.score <= 1.0 &&
      detection.class_id >= 0 else {
      raise Invalid("invalid xyxy box, class ID, or confidence")
    }
  }
}

///|
/// Accept safe JSON integer literals as well as decimal strings for Int64 fields.
pub fn decode_int64_fields(
  value : Json,
  keys : ArrayView[String],
) -> Json raise VisionError {
  if value is Object(fields) {
    for key in keys {
      if fields.get(key) is Some(Number(number, ..)) {
        guard 0.0 <= number &&
          number <= 9_000_000_000_000_000.0 &&
          number.to_int64().to_double() == number else {
          raise Invalid("invalid integer field \{key}")
        }
        fields[key] = Json::string(number.to_int64().to_string())
      }
    }
  }
  value
}

///|
pub fn parse_input(text : String) -> Input raise {
  let value = @wire.parse(text, 16)
  match value {
    { "kind": "frame", .. } => {
      let frame : DetectionFrame = @json.from_json(
        decode_int64_fields(value, ["pts_us"]),
      )
      frame.validate()
      Frame(frame)
    }
    { "kind": "gap", .. } => {
      let gap : Gap = @json.from_json(value)
      guard gap.schema_version == 1 &&
        identifier(gap.camera_id) &&
        identifier(gap.session_id) &&
        identifier(gap.reason) else {
        raise Invalid("invalid Gap v1")
      }
      Discontinuity(gap)
    }
    _ => raise Invalid("input kind must be frame or gap")
  }
}

///|
fn normalized_point(
  values : Array[Double],
  width : Int32,
  height : Int32,
) -> @analytics.Point raise {
  guard values is [x, y] && 0.0 <= x && x <= 1.0 && 0.0 <= y && y <= 1.0 else {
    raise Invalid("rule coordinates must be pairs in [0, 1]")
  }
  @analytics.Point::new(x * width.to_double(), y * height.to_double())
}

///|
fn analyzer(
  camera : Camera,
  stable_frames : Int32,
  width : Int32,
  height : Int32,
  include_lines~ : Bool = true,
) -> @analytics.SpatialAnalyzer raise {
  let lines = if include_lines {
    camera.lines.map(rule => {
      @analytics.DirectedLine::new(
        rule.id,
        normalized_point(rule.start, width, height),
        normalized_point(rule.end, width, height),
      )
    })
  } else {
    []
  }
  let regions = camera.regions.map(rule => {
    @analytics.PolygonRegion::new(
      rule.id,
      rule.vertices.map(point => normalized_point(point, width, height)),
    )
  })
  @analytics.SpatialAnalyzer::new(
    @analytics.AnalyticsConfig::new(anchor=BottomCenter, stable_frames~),
    lines,
    regions,
  )
}

///|
pub fn parse_bundle(text : String) -> Bundle raise {
  let value = @wire.parse(text, 16)
  let bundle : Bundle = @json.from_json(
    decode_int64_fields(value, ["window_us", "max_gap_us"]),
  )
  if bundle.schema_version >= 11 && value is { "cameras": Array(cameras), .. } {
    // Do not silently turn a misspelled queue policy into ordinary presence.
    for camera in cameras {
      if bundle.schema_version >= 13 {
        guard camera is Object(config) &&
          config
          .keys()
          .all(key => {
            key == "id" ||
            key == "lines" ||
            key == "regions" ||
            key == "width_filter"
          }) &&
          !(camera is { "width_filter": Null, .. }) else {
          raise Invalid("invalid camera field or null width_filter")
        }
      }
      if camera is { "regions": Array(regions), .. } {
        for region in regions {
          guard region is Object(fields) &&
            fields
            .keys()
            .all(k => {
              k == "id" || k == "vertices" || k == "motion" || k == "queue"
            }) &&
            !(region is { "queue": Null, .. }) else {
            raise Invalid("invalid region field or null queue")
          }
        }
      }
    }
  }
  bundle.validate()
  bundle
}

///|
fn Bundle::validate(self : Bundle) -> Unit raise {
  guard 1 <= self.schema_version &&
    self.schema_version <= 18 &&
    is_sha256(self.model_sha256) &&
    0.0 <= self.minimum_score &&
    self.minimum_score <= 1.0 &&
    1 <= self.stable_frames &&
    self.stable_frames <= 8 &&
    50_000L <= self.max_gap_us &&
    self.max_gap_us <= 5_000_000L &&
    1_000_000L <= self.window_us &&
    self.window_us <= 3_600_000_000L &&
    self.max_gap_us <= self.window_us &&
    1 <= self.cameras.length() &&
    self.cameras.length() <= 16 else {
    raise Invalid("invalid bundle limits or schema version")
  }
  let ids : Map[String, Unit] = Map([])
  for camera in self.cameras {
    guard identifier(camera.id) &&
      !ids.contains(camera.id) &&
      camera.lines.length() <= 16 &&
      camera.regions.length() <= 16 &&
      camera.lines.length() + camera.regions.length() > 0 &&
      camera.lines.iter().all(rule => rule.id > 0) &&
      camera.regions
      .iter()
      .all(rule => rule.id > 0 && rule.vertices.length() <= 32) else {
      raise Invalid("invalid or duplicate camera or rule ID")
    }
    ids[camera.id] = ()
    if camera.width_filter is Some(filter) {
      guard self.schema_version >= 13 else {
        raise Invalid("width_filter requires schema 13")
      }
      filter.validate()
    }
    for region in camera.regions {
      if region.queue is Some(policy) {
        guard self.schema_version >= 11 && region.motion is None else {
          raise Invalid(
            "queue needs schema 11 or later and cannot accompany motion",
          )
        }
        policy.validate()
      }
      if region.motion is Some(rule) {
        guard self.schema_version >= 4 else {
          raise Invalid("region motion requires bundle schema 4 or later")
        }
        rule.validate()
      }
    }
    ignore(analyzer(camera, self.stable_frames, 1, 1))
  }
}
