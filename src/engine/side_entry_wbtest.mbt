///|
/// A partially visible box emerges near the endpoint. It starts outside
/// the finite line and grows before the observed crossing.
fn side_entry(
  version : Int32,
  right~ : Bool = false,
  reverse~ : Bool = false,
  downward~ : Bool = false,
  origin~ : Double = 0.4,
  approach~ : Double = 0.4,
  before~ : Double = 0.45,
  after~ : Double = 0.55,
  left~ : Double = 0.0,
  width~ : Double = 10.0,
  top~ : Bool = false,
  inside~ : Bool = false,
  step~ : Int64 = 80_000L,
) -> Array[VisionEvent] raise {
  let base = test_bundle()
  let y = if top { 0.38 } else { 0.5 }
  let edge = if inside { 0.04 } else { 0.1 }
  let line : LineRule = { id: 1, start: [edge, y], end: [1.0 - edge, y], }
  base.cameras[0].lines[0] = if reverse {
    { ..line, start: line.end, end: line.start, }
  } else {
    line
  }
  let camera = Engine::new({ ..base, schema_version: version, })
  let events = []
  for i, distance in [7.0, 6.0, 4.0, 1.0, -2.0, -5.0, -8.0, -12.0] {
    let w = [width, 15.0, 20.0, 22.0, 22.0, 22.0, 22.0, 22.0][i]
    let x = [left, 1.0, 2.0, 6.0, 11.0, 17.0, 24.0, 31.0][i]
    let score = match i {
      0 => origin
      2 => approach
      3 => before
      4 => after
      _ => 0.4
    }
    let bottom = y * 100.0 + (if downward { -distance } else { distance })
    let frame = test_frame(i + 1, 50.0, bottom~, score~)
    let box = frame.detections[0].xyxy
    box[0] = if right { 100.0 - x - w } else { x }
    box[2] = box[0] + w
    let frame = { ..frame, pts_us: i.to_int64() * step, }
    events.push_iter(camera.apply(frame).events.iter())
  }
  events
}

///|
test "v18 filters weak side entries at either endpoint in both directions" {
  for right in [false, true] {
    for reverse in [false, true] {
      for downward in [false, true] {
        assert_eq(side_entry(17, right~, reverse~, downward~).length(), 1)
        assert_true(side_entry(18, right~, reverse~, downward~).is_empty())
        assert_eq(
          side_entry(18, right~, reverse~, downward~, after=0.75).length(),
          1,
        )
      }
    }
  }
}

///|
test "v18 preserves well established entries, weaker expansion and sparse samples" {
  assert_eq(side_entry(18, origin=0.5).length(), 1)
  assert_eq(side_entry(18, approach=0.5).length(), 1)
  assert_eq(side_entry(18, before=0.5).length(), 1)
  assert_eq(side_entry(18, left=1.01).length(), 1)
  // The initial box touches only the top border.
  assert_eq(side_entry(18, left=2.0, top=true, downward=true).length(), 1)
  assert_eq(side_entry(18, width=11.1).length(), 1)
  assert_eq(side_entry(18, inside=true).length(), 1)
  assert_eq(side_entry(18, step=100_001L).length(), 1)
  assert_true(side_entry(18, width=11.0).is_empty())
  assert_true(side_entry(18, left=1.0, after=0.749, step=100_000L).is_empty())
}
