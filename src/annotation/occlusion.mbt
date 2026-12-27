///|
priv struct Overlap {
  id : Int32
  box : Array[Double]
  fraction : Double
  lower : Bool
}

///|
/// A lower bottom edge and substantial coverage are a review cue only.
/// Neither label continuity nor depth can be inferred from a 2D overlap.
fn Overlap::possible_foreground(self : Overlap) -> Bool {
  self.lower && self.fraction >= 0.25
}

///|
fn Overlap::prefer(self : Overlap, other : Overlap) -> Bool {
  if self.possible_foreground() != other.possible_foreground() {
    self.possible_foreground()
  } else if self.fraction != other.fraction {
    self.fraction > other.fraction
  } else {
    self.id < other.id
  }
}

///|
/// Inspect other targets only on the two observed frames of an interruption.
/// All coordinates in both frames have already passed the geometry checks.
fn strongest_overlap(
  id : Int32,
  point : Anchor,
  targets : Array[Label],
) -> Overlap? {
  let box = point.box
  let mut best = None
  for target in targets {
    if target.track_id == id {
      continue
    }
    let other = target.xyxy
    let width = box[2].min(other[2]) - box[0].max(other[0])
    let height = box[3].min(other[3]) - box[1].max(other[1])
    if width > 0.0 && height > 0.0 {
      let overlap : Overlap = {
        id: target.track_id,
        box: other,
        fraction: width / (box[2] - box[0]) * (height / (box[3] - box[1])),
        lower: other[3] > box[3],
      }
      if best is None || (best is Some(current) && overlap.prefer(current)) {
        best = Some(overlap)
      }
    }
  }
  best
}

///|
fn Anchor::evidence(
  self : Anchor,
  overlap : Overlap?,
  period : Double,
  line_px : Double,
) -> Json {
  let witness : Json = match overlap {
    None => @json.null
    Some(other) =>
      {
        "track_id": other.id,
        "xyxy": other.box,
        "target_coverage": other.fraction,
        "lower_bottom": other.lower,
      }
  }
  {
    "frame_no": self.index + 1,
    "pts_us": nearest(self.index.to_double() * period),
    "xyxy": self.box,
    "anchor_px": [(self.box[0] + self.box[2]) / 2.0, self.box[3]],
    "distance_below_line_px": self.box[3] - line_px,
    "overlap": witness,
  }
}

///|
/// Count only short breaks in an otherwise continuous source timeline.
/// The two endpoints bound a review interval. No boxes or crossings are
/// synthesized between them. A one-frame interruption may already have
/// contributed a reference under the standard two-step contact rule.
fn review_interruptions(
  input : Sequence,
  tracks : Map[Int32, Array[Anchor]],
  start : Double,
  line : Double,
  end : Double,
  period : Double,
) -> Json {
  let items : Array[Json] = []
  let mut with_overlap = 0
  let mut foreground = 0
  let mut counted = 0
  let mut pending = 0
  let line_px = line * input.height.to_double()
  for id, points in tracks {
    for i = 1; i < points.length(); i = i + 1 {
      let a = points[i - 1]
      let b = points[i]
      let missing = b.index - a.index - 1
      if missing < 1 || missing > input.fps {
        continue
      }
      let before = strongest_overlap(id, a, input.frames[a.index].targets)
      let after = strongest_overlap(id, b, input.frames[b.index].targets)
      let reason = if before is None && after is None {
        "label_gap_only"
      } else {
        with_overlap += 1
        if (before is Some(first) && first.possible_foreground()) ||
          (after is Some(last) && last.possible_foreground()) {
          foreground += 1
          "possible_foreground"
        } else {
          "box_overlap"
        }
      }
      let status = if a.y == line || b.y == line {
        "on_line"
      } else if (a.y < line) == (b.y < line) {
        "same_side"
      } else if contact(a, b, start, line, end, period) is Some(_) {
        counted += 1
        "already_counted"
      } else if missing == 1 || a.x.max(b.x) < start || a.x.min(b.x) > end {
        "outside_segment"
      } else {
        pending += 1
        "review_opposite_sides"
      }
      items.push({
        "track_id": id,
        "missing_frames": missing,
        "first_missing_us": nearest((a.index + 1).to_double() * period),
        "before": a.evidence(before, period, line_px),
        "after": b.evidence(after, period, line_px),
        "reason": reason,
        "line_status": status,
      })
    }
  }
  {
    "max_missing_frames": input.fps,
    "interruption_count": items.length(),
    "with_overlap": with_overlap,
    "possible_foreground": foreground,
    "already_counted": counted,
    "crossing_review_count": pending,
    "interruptions": items,
  }
}
