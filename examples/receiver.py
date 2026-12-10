"""Persist webhook events under their idempotency key before acknowledging."""

import argparse
import json
import re
import sqlite3
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def make_handler(database):
    with sqlite3.connect(database) as conn:
        conn.execute(
            "CREATE TABLE IF NOT EXISTS received (id TEXT PRIMARY KEY, payload TEXT NOT NULL)"
        )

    class Handler(BaseHTTPRequestHandler):
        def respond(self, status, body):
            data = json.dumps(body, separators=(",", ":")).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path != "/healthz":
                self.respond(404, {"error": "unknown path"})
                return
            with sqlite3.connect(database) as conn:
                count, = conn.execute("SELECT count(*) FROM received").fetchone()
            self.respond(200, {"received": count})

        def do_POST(self):
            if self.path != "/events":
                self.respond(404, {"error": "unknown path"})
                return
            event_id = self.headers.get("Idempotency-Key", "")
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not (0 < length <= 32768 and re.fullmatch(r"[0-9a-f]{64}", event_id)):
                    raise ValueError("invalid request length or event ID")
                payload = self.rfile.read(length).decode("utf-8")
                event = json.loads(payload)
                if not isinstance(event, dict) or event.get("event_id") != event_id or event.get("schema_version") != 1:
                    raise ValueError("invalid VisionEvent v1")
            except (ValueError, UnicodeError) as error:
                self.respond(400, {"error": str(error)})
                return
            try:
                with sqlite3.connect(database) as conn:
                    conn.execute("INSERT OR IGNORE INTO received VALUES (?, ?)", (event_id, payload))
                    existing, = conn.execute(
                        "SELECT payload FROM received WHERE id=?", (event_id,)
                    ).fetchone()
            except sqlite3.Error:
                self.respond(503, {"error": "receipt store unavailable"})
                return
            if existing != payload:
                self.respond(409, {"error": "the ID already identifies a different event"})
            else:
                self.respond(200, {"event_id": event_id})

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8788)
    args = parser.parse_args()
    server = ThreadingHTTPServer((args.host, args.port), make_handler(args.database))
    with server:
        server.serve_forever()


if __name__ == "__main__":
    main()
