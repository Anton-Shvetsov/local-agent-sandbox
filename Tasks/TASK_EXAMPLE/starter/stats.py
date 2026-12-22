"""Summary statistics for sensor measurements."""
import csv


def load(path):
    """Return a list of (sensor, value) pairs from a measurements CSV."""
    with open(path, newline="") as f:
        return [(row["sensor"], float(row["value"])) for row in csv.DictReader(f)]


def mean(values):
    return sum(values) / len(values)


def median(values):
    ordered = sorted(values)
    return ordered[len(ordered) // 2]
