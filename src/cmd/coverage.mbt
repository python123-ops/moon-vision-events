///|
/// Inspect coverage independently of detector accuracy or event labels.
/// Only intervals committed by the engine count as observed time.
async fn check_coverage(
  bundle : @engine.Bundle,
  path : String,
  occupancy_path : String,
) -> Int32 {
  let labels = @evaluation.RegionAudit::parse(
    read_text(occupancy_path, 8_388_608L),
    bundle,
  )
  let run = AuditRun::new(labels)
  let summary = replay(bundle, path, false, audit_run=run, collect_events=false)
  let regions = labels.coverage()
  let failed = regions
    .filter(r => r.coverage_fraction < @report.MINIMUM_COVERAGE)
    .map(r => r.region_id)
  write_line({
    "kind": "camera.coverage",
    "schema_version": 1,
    "bundle_id": bundle.id(),
    "camera_id": labels.camera_id,
    "session_id": labels.session_id,
    "recording_fingerprint": run.recording,
    "frames": summary.frames,
    "start_us": labels.start_us,
    "end_us": labels.end_us,
    "minimum_coverage_fraction": @report.MINIMUM_COVERAGE,
    "regions": regions,
    "failed_regions": failed,
    "passed": failed.is_empty(),
  })
  if failed.is_empty() {
    0
  } else {
    3
  }
}
