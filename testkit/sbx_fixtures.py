"""Generic fixtures the sandbox tester gives every hidden suite (loaded with -p sbx_fixtures).

Visible suites don't get them: those tests also run inside the agent container, where this
plugin is absent, so they must bring their own fixtures in their conftest.py.
"""
import os
import subprocess
from dataclasses import dataclass, field
from pathlib import Path

import pytest

WORK = Path("/work")


@dataclass
class Result:
    """Outcome of run_cmd: exit code and output (str, or bytes with text=False)."""
    args: list
    code: int
    out: object
    err: object
    cwd: str = field(default="")

    def __str__(self):
        return f"$ {' '.join(self.args)}  (cwd {self.cwd}, exit {self.code})\n--- stdout\n{self.out}\n--- stderr\n{self.err}"


@pytest.fixture
def work():
    """The agent's work/ (a private copy: changes don't reach the run)."""
    return WORK


@pytest.fixture
def suite_dir(request):
    """The suite folder (Tasks/<name>/tests/hidden), for test data shipped with the task."""
    return Path(str(request.config.rootpath))


@pytest.fixture
def clean_env(tmp_path):
    """A minimal environment with an empty HOME, C locale and UTC, without the tester's PYTHONPATH."""
    home = tmp_path / "home"
    home.mkdir(exist_ok=True)
    return {
        "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
        "HOME": str(home),
        "TMPDIR": str(tmp_path),
        "LANG": "C",
        "LC_ALL": "C",
        "TZ": "UTC",
        "PYTHONDONTWRITEBYTECODE": "1",
    }


@pytest.fixture
def run_cmd(clean_env):
    """run_cmd(args, cwd, input=None, env=None, timeout=30, text=True) -> Result.

    Never raises on a nonzero exit; fails the test on a timeout or a missing program.
    """
    def run(args, cwd, input=None, env=None, timeout=30, text=True):
        args = [str(arg) for arg in args]
        data = input.encode() if isinstance(input, str) else input
        try:
            process = subprocess.run(args, cwd=cwd, input=data, env=clean_env if env is None else env,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
        except subprocess.TimeoutExpired:
            pytest.fail(f"Timed out after {timeout}s: {' '.join(args)} (cwd {cwd})", pytrace=False)
        except FileNotFoundError:
            pytest.fail(f"Program not found: {args[0]}", pytrace=False)
        except PermissionError:
            pytest.fail(f"Program is not executable: {args[0]}", pytrace=False)
        out, err = process.stdout, process.stderr
        if text:
            out, err = out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
        return Result(args, process.returncode, out, err, str(cwd))
    return run
