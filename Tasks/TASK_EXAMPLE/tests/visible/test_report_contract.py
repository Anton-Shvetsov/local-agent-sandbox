"""Visible contract: the report runs on the provided data and lists sensors in name order."""


def test_report_runs_on_real_data(report_output):
    assert report_output.strip(), "report.py printed nothing"


def test_sensors_sorted_by_name(report_output):
    positions = {name: report_output.find(name) for name in ("east", "north", "south")}
    assert all(index >= 0 for index in positions.values()), f"missing sensors in:\n{report_output}"
    assert positions["east"] < positions["north"] < positions["south"], f"sensors not sorted by name:\n{report_output}"
