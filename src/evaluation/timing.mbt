///|
/// Sorted times admit an order-preserving maximum matching. Among equally
/// large matchings, prefer the one with the smallest total absolute offset.
/// A gap larger than the tolerance separates independent runs.
fn Group::time_pairs(self : Group, tolerance : Int64) -> Array[(Int32, Int32)] {
  let a = self.reference
  let b = self.candidate
  let pairs = []
  let mut i = 0
  let mut j = 0
  while i < a.length() && j < b.length() {
    let t = a[i].pts_us
    let u = b[j].pts_us
    if t < u - tolerance {
      i += 1
      continue
    }
    if u < t - tolerance {
      j += 1
      continue
    }
    let first = i
    let second = j
    i += 1
    j += 1
    let mut last = t.max(u)
    while true {
      if i < a.length() && a[i].pts_us - last <= tolerance {
        last = last.max(a[i].pts_us)
        i += 1
      } else if j < b.length() && b[j].pts_us - last <= tolerance {
        last = last.max(b[j].pts_us)
        j += 1
      } else {
        break
      }
    }
    let rows = i - first
    let cols = j - second
    if rows == 1 && cols == 1 {
      pairs.push((first, second))
    } else if rows > 65536 / cols {
      // Bound memory and work on dense bursts. Earliest eligible pairs
      // still give the maximum count, so release scores stay identical.
      let mut x = first
      let mut y = second
      while x < i && y < j {
        let offset = b[y].pts_us - a[x].pts_us
        if offset < -tolerance {
          y += 1
        } else if offset > tolerance {
          x += 1
        } else {
          pairs.push((x, y))
          x += 1
          y += 1
        }
      }
    } else {
      self.align_run(first, second, rows, cols, tolerance, pairs)
    }
  }
  pairs
}

///|
priv enum Step {
  SkipReference
  SkipCandidate
  Pair
}

///|
fn Group::align_run(
  self : Group,
  first : Int32,
  second : Int32,
  rows : Int32,
  cols : Int32,
  tolerance : Int64,
  pairs : Array[(Int32, Int32)],
) -> Unit {
  // (pair count, negative error) gives a lexicographic objective. Keep one
  // row of scores and just the chosen step for each suffix.
  let best = Array::make(cols + 1, (0, 0L))
  let steps = Array::make(rows * cols, Step::SkipReference)
  for i = rows - 1; i >= 0; i = i - 1 {
    let mut diagonal = (0, 0L)
    for j = cols - 1; j >= 0; j = j - 1 {
      let below = best[j]
      let index = i * cols + j
      if best[j + 1] > below {
        best[j] = best[j + 1]
        steps[index] = SkipCandidate
      }
      let delta = (self.reference[first + i].pts_us -
      self.candidate[second + j].pts_us).abs()
      if delta <= tolerance {
        let (count, reward) = diagonal
        let take = (count + 1, reward - delta)
        if take >= best[j] {
          steps[index] = Pair
          best[j] = take
        }
      }
      diagonal = below
    }
  }
  let mut i = 0
  let mut j = 0
  while i < rows && j < cols {
    match steps[i * cols + j] {
      SkipReference => i += 1
      SkipCandidate => j += 1
      Pair => {
        pairs.push((first + i, second + j))
        i += 1
        j += 1
      }
    }
  }
}
