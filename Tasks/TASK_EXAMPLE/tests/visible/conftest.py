"""Fixtures for the visible tests. They run in the agent container too, so they use only pytest and this file."""
import subprocess
import sys
from pathlib import Path

import pytest

WORK = Path("/work")
sys.path.insert(0, str(WORK))   # the agent's stats.py and report.py


@pytest.fixture
def report_output(tmp_path):
    """stdout of `python report.py data/measurements.csv`, run outside /work."""
    result = subprocess.run([sys.executable, str(WORK / "report.py"), str(WORK / "data" / "measurements.csv")],
                            cwd=tmp_path, capture_output=True, text=True, timeout=60)
    assert result.returncode == 0, f"report.py failed ({result.returncode}):\n{result.stderr}"
    return result.stdout
