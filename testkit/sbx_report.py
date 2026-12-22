"""pytest plugin of the sandbox tester: records each test's outcome and checks fixtures in preflight.

Loaded with -p sbx_report by testkit/run.py for every suite. One JSON line per test goes to --sbx-out
as soon as the test finishes, so the results of a run that hits its time limit are kept.
"""
import json
import numbers
from pathlib import Path

import pytest

MESSAGE_LIMIT = 2000


def pytest_addoption(parser):
    group = parser.getgroup("sbx", "sandbox tester")
    group.addoption("--sbx-suite", default="tests", help="Suite name used as the prefix of test ids")
    group.addoption("--sbx-out", default=None, help="JSON lines file for per-test results")
    group.addoption("--sbx-preflight", action="store_true", help="Fail collection on unknown fixtures or bad weights")


def pytest_configure(config):
    config.addinivalue_line("markers", "weight(n): score weight of the test (positive number, default 1)")
    if config.getoption("sbx_out") and not config.getoption("sbx_preflight"):
        config.pluginmanager.register(Recorder(config), "sbx_recorder")


def item_weight(item):
    marker = item.get_closest_marker("weight")
    if marker is None:
        return 1
    value = marker.args[0] if marker.args else marker.kwargs.get("n")
    if isinstance(value, bool) or not isinstance(value, numbers.Real) or value <= 0:
        raise ValueError(f"{item.nodeid}: weight must be a positive number, got {value!r}")
    return value


def missing_fixtures(item):
    info = getattr(item, "_fixtureinfo", None)
    if info is None:   # not a python function test (doctest, custom item)
        return []
    params = getattr(getattr(item, "callspec", None), "params", {})
    return [name for name in item.fixturenames
            if name != "request" and name not in params and not info.name2fixturedefs.get(name)]


@pytest.hookimpl(trylast=True)
def pytest_collection_modifyitems(session, config, items):
    if not config.getoption("sbx_preflight"):
        return
    problems = []
    for item in items:
        missing = missing_fixtures(item)
        if missing:
            problems.append(f"{item.nodeid}: unknown fixture(s) {', '.join(missing)}")
        try:
            item_weight(item)
        except ValueError as error:
            problems.append(str(error))
    if problems:
        suite = config.getoption("sbx_suite")
        pytest.exit(f"Preflight of the {suite} suite failed. Provide these fixtures in the suite's conftest.py "
                    "(visible tests cannot use harness fixtures):\n  " + "\n  ".join(problems), returncode=4)
    if not items:
        pytest.exit(f"Preflight of the {config.getoption('sbx_suite')} suite failed: no tests collected", returncode=5)


def short_message(report):
    longrepr = report.longrepr
    if longrepr is None:
        return ""
    if isinstance(longrepr, tuple) and len(longrepr) == 3:   # skip: (path, line, reason)
        return str(longrepr[2])
    crash = getattr(longrepr, "reprcrash", None)
    text = getattr(report, "longreprtext", "") or str(longrepr)
    if crash is not None and getattr(crash, "message", None):
        # The crash line plus the tail of the traceback text, which holds assertion details.
        tail = text[-MESSAGE_LIMIT:] if len(text) > MESSAGE_LIMIT else text
        message = crash.message if crash.message in tail else crash.message + "\n" + tail
    else:
        message = text
    return message[:MESSAGE_LIMIT]


class Recorder:
    def __init__(self, config):
        self.suite = config.getoption("sbx_suite")
        self.path = Path(config.getoption("sbx_out"))
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.path.write_text("")
        self.weights = {}
        self.pending = {}

    def write(self, record):
        with self.path.open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(record) + "\n")

    @pytest.hookimpl(trylast=True)
    def pytest_collection_modifyitems(self, items):
        for item in items:
            try:
                self.weights[item.nodeid] = item_weight(item)
            except ValueError:
                self.weights[item.nodeid] = 1

    def pytest_collectreport(self, report):
        if report.failed:
            self.write({"id": f"{self.suite}/{report.nodeid or '<collection>'}", "suite": self.suite,
                        "outcome": "error", "duration": 0.0, "weight": 1,
                        "message": "collection failed: " + short_message(report)})

    def pytest_runtest_logreport(self, report):
        state = self.pending.setdefault(report.nodeid, {"outcome": None, "duration": 0.0, "message": ""})
        state["duration"] += getattr(report, "duration", 0.0) or 0.0
        xfail = hasattr(report, "wasxfail")
        if report.when == "setup":
            if report.failed:
                state["outcome"], state["message"] = "error", short_message(report)
            elif report.skipped:
                state["outcome"] = "xfailed" if xfail else "skipped"
                state["message"] = report.wasxfail if xfail else short_message(report)
        elif report.when == "call":
            if report.passed:
                state["outcome"] = "xpassed" if xfail else "passed"
            elif report.skipped:
                state["outcome"] = "xfailed" if xfail else "skipped"
                state["message"] = report.wasxfail if xfail else short_message(report)
            else:
                state["outcome"], state["message"] = "failed", short_message(report)
        elif report.when == "teardown":
            if report.failed and state["outcome"] in (None, "passed", "xpassed", "skipped"):
                state["outcome"] = "error"
                state["message"] = "teardown failed: " + short_message(report)
            del self.pending[report.nodeid]
            self.write({"id": f"{self.suite}/{report.nodeid}", "suite": self.suite,
                        "outcome": state["outcome"] or "error", "duration": round(state["duration"], 3),
                        "weight": self.weights.get(report.nodeid, 1), "message": state["message"]})
