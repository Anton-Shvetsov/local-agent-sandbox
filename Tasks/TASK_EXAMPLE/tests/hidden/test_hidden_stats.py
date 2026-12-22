"""Hidden checks of the fixed statistics and the extended report, computed independently from the CSV."""
import csv
import re
import statistics
import sys

import pytest


@pytest.fixture
def stats(work, monkeypatch):
    monkeypatch.syspath_prepend(str(work))
    sys.modules.pop("stats", None)
    import stats as module
    return module


@pytest.mark.weight(2)
@pytest.mark.parametrize("values, expected", [([4.0, 1.0, 3.0, 2.0], 2.5), ([3.0, 1.0, 2.0], 2.0), ([7.0], 7.0),
                                              ([1.0, 2.0], 1.5), ([-1.0, -3.0, 10.0, 2.0], 0.5)])
def test_median(stats, values, expected):
    assert stats.median(list(values)) == pytest.approx(expected)


def test_median_does_not_reorder_input(stats):
    values = [3.0, 1.0, 2.0]
    stats.median(values)
    assert values == [3.0, 1.0, 2.0]


def test_mean_single_value(stats):
    assert stats.mean([4.5]) == pytest.approx(4.5)


def expected_stats(path):
    values, skipped = {}, {}
    with open(path, newline="") as stream:
        for row in csv.DictReader(stream):
            sensor = row["sensor"]
            values.setdefault(sensor, [])
            skipped.setdefault(sensor, 0)
            try:
                values[sensor].append(float(row["value"]))
            except ValueError:
                skipped[sensor] += 1
    return {sensor: {"mean": statistics.mean(v), "min": min(v), "max": max(v), "median": statistics.median(v),
                     "skipped": skipped[sensor]} for sensor, v in values.items()}


@pytest.fixture
def report(work, run_cmd, tmp_path):
    result = run_cmd([sys.executable, work / "report.py", work / "data" / "measurements.csv"], cwd=tmp_path, timeout=60)
    assert result.code == 0, str(result)
    return result.out


def sensor_text(report, sensor, sensors):
    """The part of the report about one sensor: from its name to the next sensor's name."""
    start = report.find(sensor)
    assert start >= 0, f"{sensor} missing from the report:\n{report}"
    ends = [report.find(other, start + len(sensor)) for other in sensors if other != sensor]
    ends = [index for index in ends if index > start]
    return report[start:min(ends) if ends else len(report)]


@pytest.mark.weight(3)
@pytest.mark.parametrize("measure", ["mean", "min", "max", "median"])
def test_report_values(report, work, measure):
    expected = expected_stats(work / "data" / "measurements.csv")
    for sensor, numbers in expected.items():
        text = sensor_text(report, sensor, expected)
        assert measure in text.lower(), f"{measure} missing for {sensor}:\n{text}"
        found = [float(x) for x in re.findall(r"-?\d+(?:\.\d+)?", text)]
        assert any(abs(x - numbers[measure]) < 0.01 for x in found), \
            f"{sensor}: expected {measure} {numbers[measure]:.2f} in:\n{text}"


@pytest.mark.weight(2)
def test_report_skipped_counts(report, work):
    expected = expected_stats(work / "data" / "measurements.csv")
    assert "skip" in report.lower(), f"no skipped counts in:\n{report}"
    for sensor, numbers in expected.items():
        text = sensor_text(report, sensor, expected)
        found = [float(x) for x in re.findall(r"-?\d+(?:\.\d+)?", text)]
        assert numbers["skipped"] in found, f"{sensor}: expected {numbers['skipped']} skipped in:\n{text}"
