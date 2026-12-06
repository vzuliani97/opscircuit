#!/usr/bin/env python3
"""Turn game-day drill logs into incident metrics, and fail when an outage was not alerted in time.

The drills in scripts/drills.sh write one line per event, "HH:MM:SS  message". This tool reads those logs and
reports, for each drill:

  outage drills         time to detect (first pending alert), time to alert (first firing alert, which pages
                        someone) and time to recover, all measured from the moment the fault was injected;
  bad-deploy drills     time until the broken pods were seen crash-looping and time to roll back;
  unsigned-image drills whether the unsigned image was denied and the signed one admitted.

With --max-time-to-alert SECONDS it exits 1 when any outage drill paged later than that, or never paged at all,
which is how the 2026-10-30 postmortem's finding (a full outage that never fired an alert) becomes a check.

Usage:
    python3 tools/drill_report/drill_report.py docs/incidents/drill-*.log
    python3 tools/drill_report/drill_report.py --json docs/incidents/drill-outage-after-fix.log
    python3 tools/drill_report/drill_report.py --max-time-to-alert 180 docs/incidents/drill-outage-after-fix.log
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import asdict, dataclass, field
from pathlib import Path

LINE = re.compile(r"^(?P<time>\d{2}:\d{2}:\d{2})\s+(?P<message>.*)$")
ALERT = re.compile(r"(?P<name>[A-Za-z0-9_]+)\((?P<state>pending|firing)\)")


@dataclass
class Event:
    seconds: int  # seconds since the first line of the log, across midnight if needed
    message: str


@dataclass
class DrillReport:
    file: str
    kind: str
    started: str
    seconds_to_detect: int | None = None
    seconds_to_alert: int | None = None
    seconds_to_recover: int | None = None
    alert_names: list[str] = field(default_factory=list)
    outcome: str = ""


def parse_events(text: str) -> list[Event]:
    """Timestamped lines only; tool noise such as kubectl warnings is skipped."""
    events: list[Event] = []
    first: int | None = None
    previous: int | None = None
    day = 0
    for raw in text.splitlines():
        match = LINE.match(raw.strip())
        if not match:
            continue
        hours, minutes, secs = (int(part) for part in match["time"].split(":"))
        clock = hours * 3600 + minutes * 60 + secs  # a clock time of day, not a timezone-aware instant
        if previous is not None and clock < previous:
            day += 86400  # the drill ran past midnight
        previous = clock
        moment = clock + day
        first = moment if first is None else first
        events.append(Event(moment - first, match["message"].strip()))
    return events


def _kind(events: list[Event]) -> str:
    start = events[0].message if events else ""
    for kind in ("outage", "bad-deploy", "unsigned-image"):
        if f"START {kind} drill" in start:
            return kind
    raise ValueError(f"not a drill log: first line is {start!r}")


def _first(events: list[Event], predicate) -> Event | None:
    return next((e for e in events if predicate(e.message)), None)


def report(path: Path) -> DrillReport:
    events = parse_events(path.read_text(encoding="utf-8"))
    kind = _kind(events)
    result = DrillReport(file=path.name, kind=kind, started=path.read_text(encoding="utf-8").split()[0])

    if kind == "outage":
        inject = _first(events, lambda m: m.startswith("Inject:"))
        if inject is None:
            raise ValueError(f"{path.name}: outage drill without an Inject line")
        pending = _first(events, lambda m: "(pending)" in m or "(firing)" in m)
        firing = _first(events, lambda m: "(firing)" in m)
        recovered = _first(events, lambda m: m.startswith("Recovered"))
        result.alert_names = sorted({a["name"] for e in events for a in ALERT.finditer(e.message)})
        result.seconds_to_detect = pending.seconds - inject.seconds if pending else None
        result.seconds_to_alert = firing.seconds - inject.seconds if firing else None
        result.seconds_to_recover = recovered.seconds - inject.seconds if recovered else None
        result.outcome = (f"paged after {result.seconds_to_alert} s" if firing
                          else "outage never paged anyone")

    elif kind == "bad-deploy":
        inject = _first(events, lambda m: m.startswith("Inject:"))
        crash = _first(events, lambda m: "CrashLoopBackOff" in m)
        undo = _first(events, lambda m: "rollout undo" in m)
        end = _first(events, lambda m: m.startswith("END"))
        if inject is None:
            raise ValueError(f"{path.name}: bad-deploy drill without an Inject line")
        result.seconds_to_detect = crash.seconds - inject.seconds if crash else None
        result.seconds_to_recover = end.seconds - inject.seconds if end and undo else None
        healthy = all("Health: 200" in e.message for e in events if "Health:" in e.message)
        result.outcome = ("rolled back, users kept getting 200" if undo and healthy
                          else "rolled back" if undo else "not rolled back")

    else:  # unsigned-image
        denied = _first(events, lambda m: m.startswith("DENIED"))
        admitted = _first(events, lambda m: m.startswith("ADMITTED"))
        result.outcome = ("unsigned image denied, signed image admitted" if denied and admitted
                          else "policy did not behave as expected")
    return result


def render_table(reports: list[DrillReport]) -> str:
    def s(value: int | None) -> str:
        return "never" if value is None else f"{value} s"

    rows = ["| Drill | Detect | Alert | Recover | Outcome |", "|---|---|---|---|---|"]
    for r in reports:
        alert = s(r.seconds_to_alert) if r.kind == "outage" else "n/a"
        detect = s(r.seconds_to_detect) if r.kind != "unsigned-image" else "n/a"
        recover = s(r.seconds_to_recover) if r.kind != "unsigned-image" else "n/a"
        rows.append(f"| {r.file} | {detect} | {alert} | {recover} | {r.outcome} |")
    return "\n".join(rows)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("logs", nargs="+", type=Path)
    parser.add_argument("--json", action="store_true", help="print JSON instead of a Markdown table")
    parser.add_argument("--max-time-to-alert", type=int, metavar="SECONDS",
                        help="exit 1 if an outage drill paged later than this, or never")
    args = parser.parse_args(argv)

    reports = [report(path) for path in args.logs]
    print(json.dumps([asdict(r) for r in reports], indent=2) if args.json else render_table(reports))

    if args.max_time_to_alert is not None:
        late = [r for r in reports if r.kind == "outage"
                and (r.seconds_to_alert is None or r.seconds_to_alert > args.max_time_to_alert)]
        for r in late:
            print(f"FAIL {r.file}: {r.outcome} (limit {args.max_time_to_alert} s)", file=sys.stderr)
        return 1 if late else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
