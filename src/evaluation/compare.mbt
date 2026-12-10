///|
#derive(ToJson, FromJson)
pub(all) struct ReferenceEvent {
  camera_id : String
  session_id : String
  rule_id : Int32
  direction : String
  pts_us : Int64
}

///|
pub extend ReferenceEvent with ToJson::{to_json}

///|
pub extend ReferenceEvent with FromJson::{from_json}

///|
#derive(ToJson)
pub(all) struct Score {
  tp : Int32
  fp : Int32
  fn_count : Int32
  precision : Double
  recall : Double
  f1 : Double
  count_wape : Double?
}

///|
pub extend Score with ToJson::{to_json}

///|
#derive(ToJson)
pub(all) struct Match {
  reference : ReferenceEvent
  candidate : ReferenceEvent
  offset_us : Int64
}

///|
pub extend Match with ToJson::{to_json}

///|
#derive(ToJson)
pub(all) struct SceneScore {
  camera_id : String
  session_id : String
  metrics : Score
}

///|
pub extend SceneScore with ToJson::{to_json}

///|
#derive(ToJson)
pub(all) struct EventReport {
  score : Score
  scenes : Array[SceneScore]
  matched : Array[Match]
  missing : Array[ReferenceEvent]
  added : Array[ReferenceEvent]
}

///|
pub extend EventReport with ToJson::{to_json}

///|
pub fn parse_reference(text : String) -> Array[ReferenceEvent] raise {
  guard @json.parse(text, max_nesting_depth=8, reject_duplicate_keys=true)
    is Array(items) else {
    raise @engine.Invalid("references must be a JSON array")
  }
  let references : Array[ReferenceEvent] = items.map(item => {
    @json.from_json(@engine.decode_int64_fields(item, ["pts_us"]))
  })
  guard references.length() > 0 else {
    raise @engine.Invalid("the reference set has no labelled crossings")
  }
  for reference in references {
    guard @engine.identifier(reference.camera_id) &&
      @engine.identifier(reference.session_id) &&
      reference.rule_id > 0 &&
      (
        reference.direction == "left_to_right" ||
        reference.direction == "right_to_left"
      ) &&
      reference.pts_us >= 0L &&
      reference.pts_us <= 9_000_000_000_000_000L else {
      raise @engine.Invalid("invalid reference event")
    }
  }
  references
}

///|
pub fn of_event(event : @engine.VisionEvent) -> ReferenceEvent {
  {
    camera_id: event.camera_id,
    session_id: event.session_id,
    rule_id: event.rule_id,
    direction: event.direction,
    pts_us: event.pts_us,
  }
}

///|
fn ReferenceEvent::scene(self : ReferenceEvent) -> String {
  "\{self.camera_id}/\{self.session_id}"
}

///|
fn ReferenceEvent::group(self : ReferenceEvent) -> String {
  "\{self.scene()}/\{self.rule_id}/\{self.direction}"
}

///|
priv struct Group {
  reference : Array[ReferenceEvent]
  candidate : Array[ReferenceEvent]
}

///|
priv struct Tally {
  mut tp : Int32
  mut fp : Int32
  mut fn_count : Int32
  mut abs_error : Int32
}

///|
fn Tally::new() -> Tally {
  { tp: 0, fp: 0, fn_count: 0, abs_error: 0, }
}

///|
fn Tally::score(tally : Tally) -> Score {
  let { tp, fp, fn_count, abs_error, } = tally
  let positive = tp + fn_count
  let predicted = tp + fp
  let denominator = positive + predicted
  {
    tp,
    fp,
    fn_count,
    precision: if predicted == 0 {
      0.0
    } else {
      tp.to_double() / predicted.to_double()
    },
    recall: if positive == 0 {
      0.0
    } else {
      tp.to_double() / positive.to_double()
    },
    f1: if denominator == 0 {
      0.0
    } else {
      2.0 * tp.to_double() / denominator.to_double()
    },
    count_wape: if positive == 0 {
      None
    } else {
      Some(abs_error.to_double() / positive.to_double())
    },
  }
}

///|
fn Tally::add(self : Tally, other : Tally) -> Unit {
  self.tp += other.tp
  self.fp += other.fp
  self.fn_count += other.fn_count
  self.abs_error += other.abs_error
}

///|
fn group_for(groups : Map[String, Group], key : String) -> Group {
  match groups.get(key) {
    Some(group) => group
    None => {
      let group = { reference: [], candidate: [], }
      groups[key] = group
      group
    }
  }
}

///|
/// Match earliest compatible events in the same camera, session, rule and direction.
/// Sorted interval matching maximizes the number of pairs within the tolerance.
pub fn evaluate(
  reference : Array[ReferenceEvent],
  candidate : Array[ReferenceEvent],
  tolerance_us~ : Int64 = 500_000L,
) -> EventReport raise @engine.VisionError {
  guard 0L <= tolerance_us && tolerance_us <= 5_000_000L else {
    raise @engine.Invalid("invalid event tolerance")
  }
  let groups : Map[String, Group] = Map([])
  for event in reference {
    group_for(groups, event.group()).reference.push(event)
  }
  for event in candidate {
    group_for(groups, event.group()).candidate.push(event)
  }
  let matched = []
  let missing = []
  let added = []
  let total = Tally::new()
  let per_scene : Map[String, (ReferenceEvent, Tally)] = Map([])
  let keys = groups.keys().to_array()
  keys.sort()
  for key in keys {
    let group = groups[key]
    let truth = group.reference
    let predictions = group.candidate
    let example = if truth.length() > 0 { truth[0] } else { predictions[0] }
    let scene = example.scene()
    let scene_tally = match per_scene.get(scene) {
      Some((_, tally)) => tally
      None => {
        let tally = Tally::new()
        per_scene[scene] = (example, tally)
        tally
      }
    }
    truth.sort_by((a, b) => a.pts_us.compare(b.pts_us))
    predictions.sort_by((a, b) => a.pts_us.compare(b.pts_us))
    let mut i = 0
    let mut j = 0
    let counts = Tally::new()
    counts.abs_error = (truth.length() - predictions.length()).abs()
    while i < truth.length() && j < predictions.length() {
      let expected = truth[i]
      let actual = predictions[j]
      let offset = actual.pts_us - expected.pts_us
      if offset < -tolerance_us {
        added.push(actual)
        j += 1
        counts.fp += 1
      } else if offset > tolerance_us {
        missing.push(expected)
        i += 1
        counts.fn_count += 1
      } else {
        matched.push({
          reference: expected,
          candidate: actual,
          offset_us: offset,
        })
        i += 1
        j += 1
        counts.tp += 1
      }
    }
    for remaining in i..<truth.length() {
      missing.push(truth[remaining])
      counts.fn_count += 1
    }
    for remaining in j..<predictions.length() {
      added.push(predictions[remaining])
      counts.fp += 1
    }
    scene_tally.add(counts)
    total.add(counts)
  }
  let scenes = per_scene
    .values()
    .map(pair => {
      let (example, tally) = pair
      {
        camera_id: example.camera_id,
        session_id: example.session_id,
        metrics: tally.score(),
      }
    })
    .to_array()
  { score: total.score(), scenes, matched, missing, added, }
}

///|
pub fn regression(
  baseline : Score,
  candidate : Score,
  maximum_loss~ : Double = 0.02,
) -> Bool {
  if candidate.f1 + maximum_loss < baseline.f1 {
    return true
  }
  match (baseline.count_wape, candidate.count_wape) {
    (Some(before), Some(after)) => after > before + maximum_loss
    _ => false
  }
}
