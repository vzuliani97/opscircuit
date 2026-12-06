"""Checks the report against the real drill logs in docs/incidents, plus edge cases."""
from pathlib import Path

import pytest

from drill_report import main, parse_events, report

LOGS = Path(__file__).resolve().parents[3] / "docs" / "incidents"


def test_outage_before_the_fix_never_paged():
    r = report(LOGS / "drill-outage-before-fix.log")
    assert r.kind == "outage"
    assert r.seconds_to_detect == 22  # one pending blip, then the series vanished
    assert r.seconds_to_alert is None
    assert r.seconds_to_recover == 224
    assert r.outcome == "outage never paged anyone"


def test_outage_after_the_fix_pages_in_under_two_minutes():
    r = report(LOGS / "drill-outage-after-fix.log")
    assert r.alert_names == ["PayPointBackendAbsent"]
    assert r.seconds_to_detect == 41
    assert r.seconds_to_alert == 114
    assert r.seconds_to_recover == 224


def test_bad_deploy_is_seen_and_rolled_back_without_user_impact():
    r = report(LOGS / "drill-bad-deploy.log")
    assert r.kind == "bad-deploy"
    assert r.seconds_to_detect == 11
    assert r.seconds_to_recover == 88
    assert r.outcome == "rolled back, users kept getting 200"


def test_unsigned_image_is_denied_and_signed_one_admitted():
    r = report(LOGS / "drill-unsigned-image.log")
    assert r.outcome == "unsigned image denied, signed image admitted"


def test_gate_fails_when_an_outage_never_paged(capsys):
    code = main(["--max-time-to-alert", "180", str(LOGS / "drill-outage-before-fix.log")])
    assert code == 1
    assert "never paged" in capsys.readouterr().err


def test_gate_passes_after_the_fix():
    assert main(["--max-time-to-alert", "180", str(LOGS / "drill-outage-after-fix.log")]) == 0


def test_gate_fails_when_paging_is_slower_than_the_limit():
    assert main(["--max-time-to-alert", "60", str(LOGS / "drill-outage-after-fix.log")]) == 1


def test_timestamps_crossing_midnight_keep_counting():
    events = parse_events("23:59:50  START outage drill\n23:59:55  Inject: x\n00:00:10  Health: 000. Alerts: A(firing)\n")
    assert [e.seconds for e in events] == [0, 5, 20]


def test_lines_without_a_timestamp_are_ignored():
    events = parse_events("01:00:00  START outage drill\nWarning: noise from kubectl\n01:00:05  Inject: x\n")
    assert [e.message for e in events] == ["START outage drill", "Inject: x"]


def test_rejects_files_that_are_not_drill_logs(tmp_path):
    bogus = tmp_path / "notes.log"
    bogus.write_text("01:00:00  hello\n")
    with pytest.raises(ValueError, match="not a drill log"):
        report(bogus)
