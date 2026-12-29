"""Exercise the acceptance demo in a local browser. Requires Playwright and Chrome."""

import argparse
import base64
import csv
import io
import json
from copy import deepcopy
from pathlib import Path

from playwright.sync_api import sync_playwright


def check(page, args):
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.set_default_timeout(10_000)
    page.goto(args.url)
    page.wait_for_selector("#shift-events tr button")
    assert page.locator("#total").text_content() == "3"
    assert page.locator("#sessions").text_content() == "3"
    assert page.locator("#lines tr").count() == 2

    def capture(name):
        if args.output:
            page.screenshot(path=args.output / f"{name}.png", animations="disabled")

    capture("shift")
    for kind in ["json", "csv"]:
        with page.expect_download() as download:
            page.click(f"#{kind}")
        content = download.value.path().read_text(encoding="utf-8-sig")
        if kind == "json":
            report = json.loads(content)
            assert len(report["events"]) == int(report["retained_events"]) == 3
            ids = [item["event"]["event_id"] for item in report["events"]]
        else:
            rows = list(csv.reader(io.StringIO(content)))
            assert rows[0][-1] == "raw_contact_us" and all(row[-1] == "" for row in rows[1:])
            assert len(rows) == 4 and all(key in row for key, row in zip(ids, rows[1:], strict=True))
    page.locator("#shift-events button").first.click()
    page.click("#demo-video")
    page.wait_for_function("""() => {
        const video = document.querySelector('#video');
        return video.readyState >= 2 && !video.seeking && Math.abs(video.currentTime - 0.4) < 0.01;
    }""")
    assert page.locator("#overlay").is_visible()
    capture("review")
    page.click("#close")
    page.locator("#shift-events button").last.click()
    assert page.locator("#detach").is_disabled()
    page.click("#review-session")
    page.wait_for_selector("#session-regions tr")
    assert page.locator("#session-regions tr").count() == 2
    assert page.locator("#coverage-session").input_value() == "resume"
    assert page.locator("#gaps tr").count() >= 1
    capture("coverage")
    page.click("button[aria-controls=live]")
    page.wait_for_selector("#events tr")
    assert page.locator("#events tr").count() == 3
    capture("events")

    # A failed first request must not leave the new filter stuck in editing mode.
    endpoint = "**/v1/events?camera=gate&**"
    page.route(endpoint, lambda route: route.fulfill(status=503), times=1)
    with page.expect_response(endpoint) as first:
        page.select_option("#camera", "gate")
    assert first.value.status == 503
    page.wait_for_selector("#events tr")
    assert not page.locator("#live-notice").text_content()
    assert page.locator("#export").is_enabled()
    page.fill("#live-session", "unsent")
    page.evaluate("() => live.refresh()")
    assert "请重新查询" in page.locator("#live-notice").text_content()
    assert page.locator("#export").is_disabled()
    page.select_option("#camera", "")
    page.wait_for_function("document.querySelectorAll('#events tr').length === 3")
    page.click("button[aria-controls=compare]")
    page.click("#example")
    page.wait_for_selector("#scores tr")
    assert page.locator("#scenes tr").count() == 3
    capture("compare")
    page.click("#audit-example")
    page.wait_for_selector("#audit-regions tr")
    assert page.locator("#audit-regions tr").count() == 2
    assert page.locator("#verdict").text_content() == "候选版本通过"
    assert "0.2 秒" in page.locator("#audit-regions").inner_text()
    capture("audit")
    inconsistent = json.loads(page.locator("#example-audit").text_content())
    inconsistent["occupancy"]["regions"][0]["candidate"]["window_mae"] = 0.5
    page.set_input_files("#comparison", {"name": "inconsistent.json", "mimeType": "application/json",
                                         "buffer": json.dumps(inconsistent).encode()})
    page.wait_for_selector("#compare-notice:not(:empty)")
    assert not page.locator("#report").is_visible()
    page.set_input_files("#comparison", Path("verification/negative-v9.json"))
    page.wait_for_function("() => document.querySelector('#verdict').textContent.includes('无越线片段出现误计')")
    assert "31–34" in page.locator("#match-summary").text_content()
    assert "F1" not in page.locator("#scores").inner_text()
    assert page.locator("#audit-regions tr").count() == 1
    capture("negative")
    page.click("#rain-example")
    assert page.locator("#verdict").text_content() == "候选版本通过"
    assert "基线误计 1 条，候选误计 0 条" in page.locator("#match-summary").text_content()
    assert page.locator("#change-rows tr").count() == 1
    assert "31–34" in page.locator("#change-rows").inner_text()
    assert "00:02.438" in page.locator("#change-rows").inner_text()
    capture("rain")
    page.click("#queue-example")
    assert "mvi_40904" in page.locator("#audit-scope").text_content()
    assert page.locator("#verdict").text_content() == "候选版本通过"
    assert "46.88 秒 → 4.88 秒" in page.locator("#audit-regions").inner_text()
    capture("queue")
    page.click("#width-example")
    assert page.locator("#verdict").text_content() == "候选版本通过"
    note = page.locator("#width-note")
    assert note.is_visible() and "19.03%" in note.inner_text()
    assert "0 → 2238" in note.inner_text().replace(",", "")
    assert "7.88 秒 → 1.68 秒" in page.locator("#audit-regions").inner_text()
    assert "1.6 秒 → 1.8 秒" in page.locator("#audit-regions").inner_text()
    assert page.locator("#change-rows tr").count() == 3
    capture("width")
    extra = json.loads(page.locator("#example-width").text_content())
    extra["width_filters"]["candidate"]["unknown"] = 1
    page.set_input_files("#comparison", {"name": "extra.json", "mimeType": "application/json",
                                        "buffer": json.dumps(extra).encode()})
    page.wait_for_selector("#compare-notice:not(:empty)")
    assert not page.locator("#report").is_visible()
    page.click("#width-example")
    assert note.is_visible()
    bad_width = json.loads(page.locator("#example-width").text_content())
    bad_width["width_rejected"]["baseline"] = "1"
    page.set_input_files("#comparison", {"name": "bad-width.json", "mimeType": "application/json",
                                        "buffer": json.dumps(bad_width).encode()})
    page.wait_for_selector("#compare-notice:not(:empty)")
    assert not page.locator("#report").is_visible()
    page.click("#slow-example")
    assert "越线指标未达标" in page.locator("#verdict").text_content()
    assert "217–232" in page.locator("#match-summary").text_content()
    assert page.locator("#change-rows tr").count() == 6
    assert page.locator("#timing-note").is_visible()
    page.select_option("#change-kind", "timing")
    assert page.locator("#change-rows tr").count() == 1
    row = page.locator("#change-rows").inner_text()
    assert all(value in row for value in ("提前 619 毫秒", "00:46.533", "00:45.913", "574–589"))
    assert not note.is_visible()
    capture("timing")
    page.click("#refine-example")
    assert "越线指标未达标" in page.locator("#verdict").text_content()
    assert "未新增确认" in page.locator("#match-summary").text_content()
    assert not page.locator("#timing-note").is_visible()
    page.select_option("#change-kind", "候选找回")
    assert page.locator("#change-rows tr").count() == 1
    row = page.locator("#change-rows").inner_text()
    assert all(value in row for value in ("初触 00:45.913751", "估计 00:46.306417", "00:46.533", "574–589"))
    capture("refine")
    for contact in (None, 45913751, "-1", "045913751", "4e7", "46306417", "46306418"):
        invalid = json.loads(page.locator("#example-refine").text_content())
        invalid["reference_changes"]["recovered"][0]["evidence"]["raw_contact_us"] = contact
        page.set_input_files("#comparison", {"name": "bad-contact.json", "mimeType": "application/json",
                                             "buffer": json.dumps(invalid).encode()})
        page.wait_for_selector("#compare-notice:not(:empty)")
        assert not page.locator("#report").is_visible(), contact
        page.click("#refine-example")
    zero = json.loads(page.locator("#example-refine").text_content())
    zero["reference_changes"]["recovered"][0]["evidence"]["raw_contact_us"] = "0"
    page.set_input_files("#comparison", {"name": "initial.json", "mimeType": "application/json",
                                         "buffer": json.dumps(zero).encode()})
    page.wait_for_function("() => document.querySelector('#change-rows').innerText.includes('初触 00:00.000000')")
    assert "未新增确认" not in page.locator("#match-summary").text_content()
    invalid = json.loads(page.locator("#example-slow").text_content())
    invalid["timing_review"][0]["offset_us"] = "0"
    page.set_input_files("#comparison", {"name": "invalid-timing.json", "mimeType": "application/json",
                                         "buffer": json.dumps(invalid).encode()})
    page.wait_for_selector("#compare-notice:not(:empty)")
    assert not page.locator("#report").is_visible()
    page.set_input_files("#comparison", Path("verification/cloudy-v10.json"))
    page.wait_for_function("() => document.querySelector('#change-page').textContent === '1–10 / 15'")
    assert not page.locator("#timing-note").is_visible()
    page.click("#change-next")
    assert page.locator("#change-rows tr").count() == 5
    assert page.locator("#change-next").is_disabled()
    page.select_option("#change-kind", "候选找回")
    assert "202–205" in page.locator("#change-rows").inner_text()
    assert page.locator("#change-prev").is_disabled()
    page.select_option("#change-kind", "两版漏计")
    assert page.locator("#change-rows tr").count() == 10
    assert page.locator("#change-next").is_disabled()
    capture("missed")
    broken = json.loads(Path("verification/cloudy-v10.json").read_bytes())
    broken["reference_changes"]["recovered"].clear()
    page.set_input_files("#comparison", {"name": "missing-hit.json", "mimeType": "application/json",
                                         "buffer": json.dumps(broken).encode()})
    page.wait_for_selector("#compare-notice:not(:empty)")
    assert not page.locator("#report").is_visible()
    page.set_input_files("#comparison", Path("verification/entry-audit-v18.json"))
    page.wait_for_function("document.querySelector('#change-rows').innerText.includes('00:35.680')")
    assert page.locator("#verdict").text_content() == "候选版本通过"
    assert page.locator("#change-rows tr").count() == 3
    assert "基线 18 次，候选 17 次" in page.locator("#delay-note").inner_text()
    assert "157807" in page.locator("#scores").inner_text()

    audit = json.loads(Path("verification/entry-audit-v18.json").read_bytes())
    for change in ("summary", "median", "missing", "duplicate", "order", "outside", "empty", "extra"):
        broken = deepcopy(audit)
        rows = broken["confirmation_trace"]["candidate"]
        if change == "summary":
            broken["candidate_confirmation_delay_us"]["p95"] = "1"
        elif change == "median":
            broken["baseline_confirmation_delay_us"]["p50"] = "124040"
        elif change == "missing":
            rows.pop()
        elif change == "duplicate":
            rows[1] = rows[0]
        elif change == "order":
            rows.reverse()
        elif change == "outside":
            rows[-1]["confirmed_pts_us"] = str(int(audit["occupancy"]["end_us"]) + 1)
        elif change == "empty":
            broken["confirmation_trace"] = None
        elif change == "extra":
            rows[0]["unknown"] = 0
        page.set_input_files("#comparison", {"name": change + ".json", "mimeType": "application/json",
                                             "buffer": json.dumps(broken).encode()})
        page.wait_for_selector("#comparison:enabled", state="attached")
        assert "确认延迟" in page.locator("#compare-notice").text_content(), change
        assert not page.locator("#report").is_visible(), change
    for kind, change, passed in (("occupied", "88.99% → 0.12%", True), ("empty", "2.19% → 99.80%", False)):
        page.set_input_files("#comparison", Path(f"verification/presence-{kind}-v10.json"))
        page.wait_for_function("text => document.querySelector('#audit-regions').innerText.includes(text)", arg=change)
        assert page.locator("#report").is_visible()
        assert (page.locator("#verdict").text_content() == "候选版本通过") == passed
        assert not page.locator("#crossing-evidence").is_visible()
        assert "仅有延迟汇总" in page.locator("#delay-note").inner_text()
    page.click("#example")
    assert not page.locator("#audit-panel").is_visible()
    assert page.locator("#scenes").is_visible()
    assert page.locator("#change-rows tr").count() == 1
    assert page.locator("#change-kind").input_value() == ""
    page.set_input_files("#comparison", {"name": "broken.json", "mimeType": "application/json", "buffer": b"{}"})
    page.wait_for_selector("#compare-notice:not(:empty)")
    assert not page.locator("#report").is_visible()
    page.click("#rain-example")
    page.click("button[aria-controls=inspection]")
    page.wait_for_selector("#inspect-body")
    detail = page.locator("#inspect-detail")
    assert "2 段待复核" in page.locator("#inspect-stat").inner_text()
    assert "80.00%" in detail.inner_text() and "末尾" in detail.inner_text()
    page.click("#inspect-detail button")
    assert "00:00.400000" in page.locator("#inspect-video-note").inner_text()
    video = json.loads(page.locator("#example-clips").text_content())["edge"]
    page.set_input_files("#inspect-media", {
        "name": "sample.mp4", "mimeType": "video/mp4", "buffer": base64.b64decode(video.split(",", 1)[1], validate=True),
    })
    page.wait_for_function("Math.abs(document.querySelector('#inspect-video').currentTime - 0.4) < 0.001")
    page.locator("#inspect-list button").last.click()
    assert "60.00%" in detail.inner_text() and "中间" in detail.inner_text()
    assert not page.locator("#inspect-video").is_visible()
    capture("inspection")

    page.click("#inspect-bus")
    page.wait_for_selector("#inspect-detail td button")
    assert "漏计 7 次" in detail.inner_text() and "6 次近线折返" in detail.inner_text()
    assert "625–626" in detail.inner_text() and "626–627" in detail.inner_text()
    assert detail.locator("td button").count() == 7
    capture("misses")

    def inspection_files(*items):
        page.set_input_files("#inspect-files", [
            {"name": f"{i}.json", "mimeType": "application/json", "buffer": json.dumps(item).encode()}
            for i, item in enumerate(items)
        ])

    batch, misses = json.loads(page.locator("#example-bus").text_content())
    inspection_files(misses)
    page.wait_for_function("document.querySelector('#inspect-verdict').textContent === '单段复核'")
    assert not page.locator("#inspect-lines").is_visible()
    for evidence in [
        [dict(misses, recording_fingerprint="0" * 64)],
        [dict(misses, candidate_bundle_id="0" * 64)],
        [dict(misses, missing_count=6)],
        [misses, misses],
    ]:
        inspection_files(batch, *evidence)
        page.wait_for_selector("#inspect-notice:not(:empty)")
        assert not page.locator("#inspect-body").is_visible()
    camera = dict(batch["cameras"][0], camera_id="second", passed=True, failed_checks=[], failed_clips=[])
    camera["lines"] = [dict(camera["lines"][0], outside_limits=0, fn_count=0, failed_checks=[])]
    inspection_files(dict(batch, cameras=[camera], passed=True, ready_cameras=1, decision="ready"))
    page.wait_for_selector("#inspect-body")
    assert "可切换" in page.locator("#inspect-verdict").inner_text()
    assert not page.locator("#inspect-grid").is_visible()
    inspection_files(dict(batch, cameras=[camera, *batch["cameras"]], total_cameras=2, audits=2, ready_cameras=1))
    page.wait_for_function("document.querySelector('#inspect-camera').value === '1'")
    assert "1/2 台机位通过" in page.locator("#inspect-verdict").inner_text()
    page.select_option("#inspect-camera", "0")
    assert not page.locator("#inspect-grid").is_visible()
    inspection_files(misses, batch)
    page.wait_for_function("document.querySelector('#inspect-camera').options.length === 1")
    page.wait_for_selector("#inspect-body")
    assert "0/1 台机位通过" in page.locator("#inspect-verdict").inner_text()
    assert detail.locator("td button").count() == 7
    page.click("#inspect-latency")
    page.wait_for_selector("#inspect-budget")
    assert "确认超时" in page.locator("#inspect-checks").inner_text()
    assert "933.760 ms" in page.locator("#inspect-line-rows").inner_text()
    assert "1305.910 ms" in detail.inner_text() and "超过时限 2 次" in detail.inner_text()
    assert "越线通过" in page.locator("#inspect-tags").inner_text()
    assert "延迟未通过" in page.locator("#inspect-tags").inner_text()
    detail.locator("td button").nth(1).click()
    assert "00:33.680000" in page.locator("#inspect-video-note").inner_text()
    if args.output:
        page.screenshot(path=args.output / "departure.png", full_page=True, animations="disabled")
    page.select_option("#inspect-threshold", "1")
    page.wait_for_function("document.querySelector('#inspect-verdict').innerText.includes('可切换')")
    assert not page.locator("#inspect-grid").is_visible()
    assert "1000 ms" in page.locator("#inspect-limit").inner_text()
    assert "0 / 1" in page.locator("#inspect-line-rows").inner_text()
    strict, normal = json.loads(page.locator("#example-latency").text_content())
    # Exercise the same selector with an array from disk and separate files in reverse order.
    page.set_input_files("#inspect-files", Path("verification/latency-v18.json"))
    page.wait_for_function("document.querySelector('#inspect-origin').textContent.includes('本地导入')")
    page.wait_for_selector("#inspect-budget")
    assert page.locator("#inspect-threshold option").all_text_contents() == ["900 ms", "1000 ms"]
    assert "需复核" in page.locator("#inspect-verdict").inner_text()
    page.select_option("#inspect-threshold", "1")
    assert "可切换" in page.locator("#inspect-verdict").inner_text()

    intermediate = deepcopy(strict)
    intermediate["max_p95_ms"] = 910
    delay = intermediate["cameras"][0]["failed_clips"][0]["failed_lines"][0]["confirmation_delay_us"]
    delay["slowest"].pop()
    delay["over_limit"] = 1
    inspection_files(dict(normal, max_p95_ms=934), intermediate, strict)
    page.wait_for_function("document.querySelector('#inspect-threshold').options.length === 3")
    assert page.locator("#inspect-threshold option").all_text_contents() == ["900 ms", "910 ms", "934 ms"]
    assert "超过时限 2 次" in detail.inner_text()
    page.select_option("#inspect-threshold", "1")
    assert "超过时限 1 次" in detail.inner_text()
    page.select_option("#inspect-threshold", "2")
    assert "可切换" in page.locator("#inspect-verdict").inner_text()
    assert not page.locator("#inspect-grid").is_visible()
    page.select_option("#inspect-threshold", "0")
    assert "需复核" in page.locator("#inspect-verdict").inner_text()
    assert "超过时限 2 次" in detail.inner_text()

    # The slowest five can stay identical even if an invalid total grows at a looser limit.
    departure = json.loads(Path("verification/departure-audit-v18.json").read_bytes())
    trace = departure["confirmation_trace"]["candidate"]

    def delay_us(event):
        return int(event["confirmed_pts_us"]) - int(event["pts_us"])

    slower = sorted((event for event in trace if delay_us(event) > 400000), key=delay_us, reverse=True)
    assert len(slower) == 8 and delay_us(slower[-1]) > 401000
    many = deepcopy(strict)
    many["max_p95_ms"] = 400
    delay = many["cameras"][0]["failed_clips"][0]["failed_lines"][0]["confirmation_delay_us"]
    delay.update(over_limit=len(slower), slowest=slower[:5])
    relaxed = dict(many, max_p95_ms=401)
    inspection_files(many, relaxed)
    page.wait_for_function("document.querySelector('#inspect-threshold').options.length === 2")
    assert "超过时限 8 次" in detail.inner_text()
    growing = deepcopy(relaxed)
    growing["cameras"][0]["failed_clips"][0]["failed_lines"][0]["confirmation_delay_us"]["over_limit"] += 1
    other_counts = deepcopy(normal)
    other_counts["cameras"][0]["lines"][0]["references"] += 1
    other_clip = deepcopy(intermediate)
    other_clip["cameras"][0]["failed_clips"][0]["recording_fingerprint"] = "a" * 64
    for items in [(strict, strict), (strict, batch), (strict, normal, misses), (strict, other_counts), (many, growing),
                  (strict, other_clip), (strict, dict(normal, candidate_bundle_id="b" * 64))]:
        inspection_files(*items)
        page.wait_for_selector("#inspect-notice:not(:empty)")
        assert "同一批录像" in page.locator("#inspect-notice").inner_text()
        assert not page.locator("#inspect-body").is_visible()
        assert not page.locator("#inspect-budget").is_visible()

    unmeasured = deepcopy(normal)
    unmeasured["cameras"][0]["lines"][0]["confirmation_delay_us"].update(measured_clips=0, worst_p95=None)
    too_many = deepcopy(normal)
    too_many["audits"] = too_many["cameras"][0]["audits"] = 20
    too_many["cameras"][0]["lines"][0]["confirmation_delay_us"]["measured_clips"] = 20
    bad_median = deepcopy(strict)
    delay = bad_median["cameras"][0]["failed_clips"][0]["failed_lines"][0]["confirmation_delay_us"]
    delay["candidate"]["p50"] = "900001"
    for altered in [dict(strict, max_p95_ms=1000), dict(normal, max_p95_ms=900), unmeasured, too_many, bad_median]:
        inspection_files(altered)
        page.wait_for_selector("#inspect-notice:not(:empty)")
        assert not page.locator("#inspect-body").is_visible()
    inspection_files(strict)
    page.wait_for_selector("#inspect-grid")
    assert not page.locator("#inspect-budget").is_visible()
    assert "933.760 ms" in detail.inner_text()
    page.set_viewport_size({"width": 390, "height": 844})
    for view in ("shift", "live", "coverage", "inspection", "compare"):
        page.click(f"button[aria-controls={view}]")
        assert page.evaluate("document.documentElement.scrollWidth <= innerWidth"), view
        if view == "shift":
            capture("mobile")
    capture("mobile-rain")
    assert page.locator("#change-rows td").last.evaluate("cell => cell.getBoundingClientRect().right <= innerWidth")
    assert not page.locator("#change-next").is_visible()
    page.click("#queue-example")
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth")
    assert "4.88 秒" in page.locator("#audit-regions").inner_text()
    page.click("#width-example")
    assert note.is_visible()
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth")
    capture("mobile-width")
    page.click("#refine-example")
    page.select_option("#change-kind", "候选找回")
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth")
    assert "初触 00:45.913751" in page.locator("#change-rows").inner_text()
    capture("mobile-refine")
    page.click("#slow-example")
    assert "初触" not in page.locator("#change-rows").inner_text()
    page.select_option("#change-kind", "timing")
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth")
    assert "574–589" in page.locator("#change-rows").inner_text()
    page.click("#audit-example")
    assert not page.locator("#crossing-evidence").is_visible()
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth")
    assert not errors, errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default="http://127.0.0.1:8787/")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--browser", default="chrome", choices=["chrome", "msedge"])
    args = parser.parse_args()
    if not __debug__:
        parser.error("verification requires Python assertions")
    if args.output:
        args.output.mkdir(exist_ok=True, parents=True)
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(channel=args.browser)
        try:
            check(browser.new_page(viewport={"width": 1440, "height": 900}), args)
        finally:
            browser.close()
    print("Workbench checks passed")


if __name__ == "__main__":
    main()
