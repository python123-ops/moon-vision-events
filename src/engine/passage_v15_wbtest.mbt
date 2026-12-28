///|
fn high_rate_crop(
  version : Int32,
  mirror~ : Bool = false,
  upward~ : Bool = false,
  interval~ : Int64 = 40_000L,
  mode~ : String = "",
  five_steps~ : Bool = false,
  stable~ : Int32 = 2,
) -> Array[VisionEvent] raise {
  let base = test_bundle()
  base.cameras[0].lines[0] = { id: 1, start: [0.1, 0.5], end: [0.9, 0.5], }
  let first = base.cameras[0]
  base.cameras.push({ ..first, id: "other", })
  let camera = Engine::new({
    ..base,
    schema_version: version,
    stable_frames: stable,
  })
  let hits = []
  let last_index = if five_steps { 8 } else { 7 }
  for i in 0..<=last_index {
    let bottom = [40.0, 43.0, 46.0, 49.0, 51.5, 51.5, 51.5, 51.5, 51.5][i]
    let top = [10.0, 13.0, 16.0, 19.0, 20.0, 21.0, 22.0, 23.0, 24.0][i]
    let near = if mode == "inward" && i == 5 {
      2.0
    } else {
      [15.0, 10.0, 6.0, 3.0, 0.0, 0.0, 0.0, 0.0, 0.0][i]
    }
    let far = if i == last_index {
      32.0
    } else if mode == "growth" && i == 5 {
      37.0
    } else {
      [52.0, 48.0, 43.0, 40.0, 36.0, 35.0, 34.0, 33.0][i]
    }
    let score = if mode == "weak" && i == 5 { 0.49 } else { 0.9 }
    let frame = test_frame(i + 1, 50.0, score~)
    let box = frame.detections[0].xyxy
    box[0] = if mirror { 100.0 - far } else { near }
    box[2] = if mirror { 100.0 - near } else { far }
    box[1] = if mode == "pause" && i == 5 {
      20.0
    } else if upward {
      40.0 - top
    } else {
      top
    }
    box[3] = if mode == "touch" && i == 5 {
      50.0
    } else if mode == "turn" && i == 5 {
      49.0
    } else if upward {
      100.0 - bottom
    } else {
      bottom
    }
    let jitter = match mode {
      "limit" if i == 5 => 10_000L
      "slow" if i == 5 => 10_001L
      "expired" if i == last_index => 1L
      _ => 0L
    }
    let at = i.to_int64() * interval + jitter
    let frame = { ..frame, pts_us: at, }
    let frame = match mode {
      "missing" if i == 5 => { ..frame, detections: [], }
      "gap" if i >= 5 => { ..frame, seq: i + 2, }
      "camera" if i >= 6 => { ..frame, camera_id: "other", }
      "session" if i >= 6 => { ..frame, session_id: "next", seq: i - 5, }
      _ => frame
    }
    hits.push_iter(camera.apply(frame).events.iter())
  }
  hits
}

///|
test "v15 accumulates a shrinking lateral exit in both directions without shifting the contact" {
  for mirror in [true, false] {
    for upward in [true, false] {
      assert_true(high_rate_crop(14, mirror~, upward~).is_empty())
      let hits = high_rate_crop(15, mirror~, upward~)
      assert_eq(hits.length(), 1)
      let hit = hits[0]
      assert_eq(hit.evidence_from_seq, 4)
      assert_eq(hit.evidence_to_seq, 8)
      assert_true((hit.pts_us - 136_000L).abs() <= 1L)
      assert_eq(hit.confirmed_pts_us, 280_000L)
      assert_eq(hit.raw_contact_us, None)
      assert_eq(
        hit.direction,
        if upward {
          "left_to_right"
        } else {
          "right_to_left"
        },
      )
    }
  }
}

///|
test "v15 uses measured time for both interval and total crop limits" {
  assert_eq(high_rate_crop(15, interval=50_000L).length(), 1)
  assert_eq(high_rate_crop(15, mode="limit").length(), 1)
  assert_true(high_rate_crop(15, mode="slow").is_empty())
  assert_eq(high_rate_crop(15, five_steps=true).length(), 1)
  assert_true(high_rate_crop(15, five_steps=true, mode="expired").is_empty())
  assert_true(high_rate_crop(15, stable=5).is_empty())
  assert_true(high_rate_crop(15, interval=80_000L).is_empty())
  let old = edge_exit(14)
  let next = edge_exit(15)
  assert_eq(next.length(), 1)
  assert_eq(next[0].pts_us, old[0].pts_us)
  assert_eq(next[0].evidence_to_seq, old[0].evidence_to_seq)
}

///|
test "v15 discards interrupted and ambiguous high rate crop evidence" {
  for
    mode in [
      "missing", "gap", "camera", "session", "weak", "growth", "pause", "turn", "touch",
      "inward",
    ] {
    assert_true(high_rate_crop(15, mode~).is_empty(), msg=mode)
  }
}
