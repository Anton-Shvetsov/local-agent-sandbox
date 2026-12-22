# Fix and extend a small data tool

Work autonomously until the task is complete. Do not ask the user questions. Resolve ambiguities yourself and record your decisions. Use English for all communication, prompts to subagents, code, documentation, and reports.

## Your role as coordinator

The main session is the router. Use the Agent tool to delegate the work to worker subagents: one to fix and extend the code, a separate one to verify it independently. You own scheduling, handoffs, review, and the final status. Have workers do all writing, coding, execution, and testing. If delegation is unavailable, report the blocker honestly.

## Environment

- Keep the entire project in /work.
- There is no internet access. You cannot install packages.
- Python 3.11 with preinstalled packages (see /opt/installed.txt) is available.
- Keep every single command under 10 minutes.

## Inputs

- /work contains starter code: `stats.py`, `report.py` and `tests/test_stats.py`.
- /work/data/measurements.csv holds hourly readings per sensor. Treat /work/data as read-only input: do not modify, move, or delete it.

## Work

1. Run the tests from /work with `python -m pytest`. Find and fix the bugs in the starter code. Do not weaken or delete existing tests.
2. `python report.py data/measurements.csv` crashes on the real data. Make it skip missing or non-numeric values and report how many it skipped per sensor.
3. Extend the report with min, max, and median per sensor, sorted by sensor name.
4. Add tests for every fix and for the new behaviour, including empty and single-value inputs.

## Final report

Write REPORT.md in /work: the bugs found and how they were fixed, the final report output on the provided data, the test results, and any decisions or remaining limitations.
