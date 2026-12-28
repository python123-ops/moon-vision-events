name = "python123-ops/moon-vision-events"

version = "0.4.0-rc.6"

readme = "PACKAGE.md"

keywords = [ "computer-vision", "tracking", "occupancy", "analytics", "rtsp" ]

repository = "https://github.com/python123-ops/moon-vision-events"

license = "Apache-2.0"

description = "Fixed-camera vision events, durable delivery, and replay evaluation"

preferred_target = "native"

source = "src"

import {
  "python123-ops/mbmot@0.3.1",
  "python123-ops/moondeteval@0.2.2",
  "moonbit-community/sqlite3@0.2.5",
  "moonbitlang/async@0.22.7",
  "moonbitlang/x@0.5.7",
}
