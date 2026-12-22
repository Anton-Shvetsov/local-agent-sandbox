"""Run one agent session up to a shared Unix deadline on Linux."""

import ctypes
import os
import signal
import subprocess
import sys
import time
from pathlib import Path


def kill_adopted_children():
    # A child subreaper adopts orphaned descendants, including detached sessions.
    children_file = Path(f"/proc/self/task/{os.getpid()}/children")
    while True:
        children = children_file.read_text().split()
        if not children:
            return
        for child in children:
            try:
                os.kill(int(child), signal.SIGKILL)
            except ProcessLookupError:
                pass
        os.waitpid(-1, 0)


def main():
    deadline = int(sys.argv[1])
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(36, 1, 0, 0, 0) != 0:  # PR_SET_CHILD_SUBREAPER
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))

    if time.time() >= deadline:
        return 124

    process = subprocess.Popen(sys.argv[2:], start_new_session=True)
    try:
        result = process.wait(timeout=max(0, deadline - time.time()))
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait()
        result = 124

    kill_adopted_children()
    return result if result >= 0 else 128 - result


if __name__ == "__main__":
    sys.exit(main())
