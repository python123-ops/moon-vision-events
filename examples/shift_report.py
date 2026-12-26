"""Fetch one shift across sessions using only the Python standard library."""

import argparse
import collections
import json
from urllib.parse import urlencode
from urllib.request import urlopen


def read_shift(gateway, camera, start, end, limit=100):
    query = {"camera": camera, "from_s": start, "to_s": end, "limit": limit, "after": 0}
    rows = []
    while True:
        with urlopen(gateway.rstrip("/") + "/v1/shift?" + urlencode(query), timeout=10) as response:
            page = json.load(response)
        if (page["camera_id"], int(page["from_s"]), int(page["to_s"])) != (camera, start, end):
            raise ValueError("gateway returned a different shift")
        if query.setdefault("until", int(page["until"])) != int(page["until"]):
            raise ValueError("cursor watermark changed, restart the export")
        previous = query["after"]
        for row in page["events"]:
            cursor = int(row["cursor"])
            if not previous < cursor <= query["until"] or not start <= int(row["created_s"]) < end:
                raise ValueError("row outside the requested time or cursor range")
            if row["event"]["camera_id"] != camera:
                raise ValueError("unexpected camera")
            rows.append(row)
            previous = cursor
        if previous != int(page["next_cursor"]) or (page["has_more"] and previous == query["after"]):
            raise ValueError("invalid pagination cursor")
        if not page["has_more"]:
            break
        query["after"] = previous

    # Pending delivery and gap totals reflect the last read. Refuse partial
    # event exports if retention removed rows between page requests.
    def group(event):
        return event["bundle_id"], event["rule_id"], event["direction"]

    totals = collections.Counter(group(row["event"]) for row in rows)
    if (len(rows) != int(page["retained_events"])
            or len({row["event"]["event_id"] for row in rows}) != len(rows)
            or totals != {group(line): int(line["count"]) for line in page["lines"]}):
        raise ValueError("event totals changed during export, request the shift again")
    return {k: v for k, v in page.items() if k not in ("has_more", "next_cursor", "events")} | {"events": rows}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("camera")
    parser.add_argument("from_s", type=int)
    parser.add_argument("to_s", type=int)
    parser.add_argument("--gateway", default="http://127.0.0.1:8787")
    parser.add_argument("--limit", type=int, default=100)
    args = parser.parse_args()
    if not 0 <= args.from_s < args.to_s or not 1 <= args.limit <= 500:
        parser.error("expected 0 <= from_s < to_s and a page size between 1 and 500")
    print(json.dumps(read_shift(args.gateway, args.camera, args.from_s, args.to_s, args.limit), indent=2))


if __name__ == "__main__":
    main()
