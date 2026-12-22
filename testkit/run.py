"""Entry point of the sandbox tester container: grade the agent's work/ with the task's pytest suites.

Layout inside the tester image (see the tester stage in the Dockerfile):
  /opt/tests/{visible,hidden}/  the task's suites (read-only)
  /opt/testkit/                 this script and the sbx_report / sbx_fixtures plugins
  /opt/task.json                the task options; "tests" holds timeout and testTimeout
  /mnt/work                     the run's work/, read-only; copied to the tmpfs /work before the tests
  /results                      output: results.json, <suite>.jsonl, <suite>.xml, pytest-<suite>.txt

Exit code 0 means results.json was written (tests may still have failed: see its status).
--preflight only collects the suites and checks that every requested fixture exists.
"""
import argparse
import json
import os
import signal
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

TESTS = Path("/opt/tests")
SOURCE = Path("/mnt/work")
WORK = Path("/work")
RESULTS = Path("/results")
SUITES = ("visible", "hidden")
DEFAULTS = {"timeout": 60, "testTimeout": 300}
PREFLIGHT_TIMEOUT = 600
SCORED = ("passed", "xpassed", "failed", "error")


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def load_config():
    config = dict(DEFAULTS)
    try:
        tests = json.loads(Path("/opt/task.json").read_text()).get("tests") or {}
    except (OSError, ValueError):
        tests = {}
    config.update({key: tests[key] for key in DEFAULTS if tests.get(key)})
    return config


def copy_work():
    if not SOURCE.is_dir():
        raise SystemExit(f"tester: {SOURCE} is not mounted")
    # -P: symlinks stay links (never followed); ownership is not preserved (the tester runs as uid 1000).
    result = subprocess.run(["cp", "-RP", "--preserve=mode,timestamps", f"{SOURCE}/.", f"{WORK}/"])
    if result.returncode:
        print(f"tester: warning: copying work/ ended with exit code {result.returncode}; some files may be missing",
              flush=True)


def pytest_command(suite, preflight, test_timeout):
    directory = TESTS / suite
    command = [sys.executable, "-P", "-m", "pytest", str(directory), "--rootdir", str(directory),
               "-p", "sbx_report", "-p", "no:cacheprovider", f"--sbx-suite={suite}",
               "-o", "console_output_style=classic", "-o", "junit_family=xunit2"]
    if suite == "hidden":
        command += ["-p", "sbx_fixtures"]
    if preflight:
        command += ["--collect-only", "-q", "--sbx-preflight"]
    else:
        command += [f"--sbx-out={RESULTS / (suite + '.jsonl')}", f"--junitxml={RESULTS / (suite + '.xml')}",
                    f"--timeout={test_timeout}", "--timeout-method=signal", "-rfE"]
    return command


def run_suite(command, log_path, seconds):
    """Runs pytest in its own process group, echoing output; returns (exit code or None on timeout, duration)."""
    started = time.monotonic()
    log = open(log_path, "w", encoding="utf-8") if log_path else None
    process = subprocess.Popen(command, cwd=WORK, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               start_new_session=True)

    def pump():
        for raw in process.stdout:
            line = raw.decode("utf-8", "replace")
            sys.stdout.write(line)
            sys.stdout.flush()
            if log:
                log.write(line)

    reader = threading.Thread(target=pump, daemon=True)
    reader.start()
    code = None
    try:
        code = process.wait(timeout=max(1, seconds))
    except subprocess.TimeoutExpired:
        print(f"\ntester: time limit reached after {int(seconds)}s, stopping the suite", flush=True)
    finally:
        try:
            os.killpg(process.pid, signal.SIGKILL)   # the suite, and anything its tests left running
        except ProcessLookupError:
            pass
        process.wait()
        reader.join(timeout=10)
        if log:
            log.close()
    return code, round(time.monotonic() - started, 3)


def read_records(path):
    records = []
    if path.is_file():
        for line in path.read_text(encoding="utf-8").splitlines():
            if line.strip():
                try:
                    records.append(json.loads(line))
                except ValueError:
                    pass
    return records


def summarize(records):
    counts = {"total": len(records), "passed": 0, "failed": 0, "errors": 0, "skipped": 0, "xfailed": 0, "xpassed": 0}
    key = {"passed": "passed", "failed": "failed", "error": "errors", "skipped": "skipped",
           "xfailed": "xfailed", "xpassed": "xpassed"}
    score = max_score = 0
    for record in records:
        counts[key.get(record["outcome"], "errors")] += 1
        if record["outcome"] in SCORED:
            max_score += record["weight"]
            if record["outcome"] in ("passed", "xpassed"):
                score += record["weight"]
    counts["score"] = score
    counts["maxScore"] = max_score
    counts["ratio"] = round(score / max_score, 4) if max_score else 0.0
    return counts


def suite_status(code):
    if code is None:
        return "timeout"
    return "ok" if code in (0, 1) else "error"   # 1: some tests failed; 2-5: interrupted, internal, usage, nothing collected


def preflight(suites):
    failed = []
    for suite in suites:
        print(f"tester: preflight of the {suite} suite", flush=True)
        code, _ = run_suite(pytest_command(suite, True, None), None, PREFLIGHT_TIMEOUT)
        if code != 0:
            failed.append(suite)
    if failed:
        print(f"tester: preflight failed for: {', '.join(failed)}", flush=True)
        return 1
    print("tester: preflight passed", flush=True)
    return 0


def grade(suites, config):
    started_at = now()
    for suite in SUITES:
        for name in (f"{suite}.jsonl", f"{suite}.xml", f"pytest-{suite}.txt"):
            (RESULTS / name).unlink(missing_ok=True)
    copy_work()
    deadline = time.monotonic() + int(config["timeout"]) * 60
    records, suite_info = [], {}
    for suite in suites:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            code, duration = None, 0.0
        else:
            print(f"tester: running the {suite} suite", flush=True)
            code, duration = run_suite(pytest_command(suite, False, int(config["testTimeout"])),
                                       RESULTS / f"pytest-{suite}.txt", remaining)
        suite_records = read_records(RESULTS / f"{suite}.jsonl")
        records += suite_records
        suite_info[suite] = {"status": suite_status(code), "exitCode": code, "duration": duration,
                             **summarize(suite_records)}
    summary = summarize(records)
    statuses = [info["status"] for info in suite_info.values()]
    if "error" in statuses:
        status = "error"
    elif "timeout" in statuses:
        status = "timeout"
    elif summary["total"] == 0:
        status = "error"
    elif summary["failed"] or summary["errors"]:
        status = "failed"
    else:
        status = "passed"
    results = {
        "schema": 1,
        "task": os.environ.get("SANDBOX_TASK", ""),
        "run": os.environ.get("SANDBOX_RUN_NAME", ""),
        "status": status,
        "startedAt": started_at,
        "finishedAt": now(),
        "timeoutMinutes": int(config["timeout"]),
        "testTimeoutSeconds": int(config["testTimeout"]),
        "summary": summary,
        "suites": suite_info,
        "tests": records,
    }
    temporary = RESULTS / ".results.json.tmp"
    temporary.write_text(json.dumps(results, indent=1) + "\n", encoding="utf-8")
    temporary.replace(RESULTS / "results.json")
    print(f"tester: {status}: {summary['passed']}/{summary['total']} passed, "
          f"score {summary['score']}/{summary['maxScore']}", flush=True)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--preflight", action="store_true", help="Collect only and check fixtures")
    args = parser.parse_args()
    suites = [suite for suite in SUITES if (TESTS / suite).is_dir()]
    if not suites:
        raise SystemExit(f"tester: no suites in {TESTS}")
    return preflight(suites) if args.preflight else grade(suites, load_config())


if __name__ == "__main__":
    sys.exit(main())
