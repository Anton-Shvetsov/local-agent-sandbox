"""Print a per-sensor summary of a measurements CSV: python report.py data/measurements.csv"""
import sys

from stats import load, mean


def main(path):
    by_sensor = {}
    for sensor, value in load(path):
        by_sensor.setdefault(sensor, []).append(value)
    for sensor, values in by_sensor.items():
        print(f"{sensor}: n={len(values)} mean={mean(values):.2f}")


if __name__ == "__main__":
    main(sys.argv[1])
