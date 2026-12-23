# Local model in Claude Code

Open a terminal in the project folder. You need Docker Desktop in Linux mode, access to the model server (currently Strata in the tailnet; see [Model route](#model-route-direct-or-tailscale)), and the model server token in `MODEL_AUTH_TOKEN` in `.env`. Building the image needs internet access.

- **Windows:** the built-in PowerShell, e.g. `./sandbox.ps1 check`.
- **macOS / Linux:** PowerShell 7 (`brew install powershell`). Run the script straight from zsh/bash: `./sandbox.ps1 ...` or `pwsh ./sandbox.ps1 ...`. On a Mac, Docker Desktop → Settings → Resources → File sharing only needs the project folder.

The commands below use `/` in paths, which works on every platform.

## Settings (.env)

Start from the template: `cp .env.example .env` (PowerShell: `Copy-Item .env.example .env`), then set `MODEL_AUTH_TOKEN` and adjust the rest for this machine (`MODEL_ROUTE=direct` on Windows with Tailscale on the host). `.env.example` has no secrets and can be shared; `.env` stays private.

The model server address, port, token, model name, context size, sampling parameters, model route and isolation-check targets live in `.env`. Both Docker Compose and `sandbox.ps1` read it; shell environment variables override values from the file. To switch to another model, change the `MODEL_*` values and run `up` or `start` (the environment is recreated).

`MODEL_AUTH_TOKEN` is the only secret in `.env`; keep the file private (`chmod 600 .env`) and don't share it. The token is never set as a container variable or shown by `docker compose config`: the script passes it to `sbx-model-relay` over stdin, where it lives on tmpfs, and the agent only gets a dummy token. Each run folder gets `run.env`, a copy of `.env` with the token replaced by `<redacted>`.

`APP_HOSTNAME` and `APP_HOST_PORT` set the address of the generated app on this machine (see [Getting started](#getting-started)); the port is published on 127.0.0.1 only.

`AGENT_API_PORT` is the loopback port inside the agent container where Claude Code reaches `sbx-model-relay`. It is not published anywhere; it only has to stay clear of ports the generated app might use, so it is not 8080 or 3000.

`CHECK_BLOCKED_TARGETS` lists `host:port` addresses the agent must not reach; the model server (and, with Tailscale, the `sbx-ts-egress` proxy) is added automatically. Add this machine's LAN IP here, e.g. `192.168.x.y:445` for SMB.

## Containers

| Service | Role | Network |
|---|---|---|
| `sbx-agent` | Claude Code with the model under test, the generated app | none (loopback only) |
| `sbx-model-relay` | accepts only `POST /v1/messages` from the agent over a Unix socket, adds the token, model and sampling | `direct`: Docker default network. `tailscale`: internal `sbx-egress` only, no internet |
| `sbx-ts-egress` | outbound-only Tailscale node (`--shields-up`) with an HTTP proxy for the relay | `sbx-egress` + `sbx-uplink`; `tailscale` route only |
| `sbx-app-port` | forwards host `127.0.0.1:APP_HOST_PORT` to the app (port 3000) in `sbx-agent` | Docker default network; `tailscale` route only (with `direct`, the relay does this) |
| `sbx-tester` | grades `work/` with the task's tests after the session (see [Automatic tests](#automatic-tests)); a one-off container: preflight in `up`/`start`/`build`, grading after the session and in `test` | none |

In `docker ps` they appear as `agent-sandbox-sbx-agent-1` and so on.

## Model route: direct or tailscale

`MODEL_ROUTE` in `.env` selects how `sbx-model-relay` reaches `MODEL_HOST:MODEL_PORT`:

- **`direct`**: from the Docker default network. Use it when the host itself is on the tailnet (the Windows setup, where Tailscale runs on Windows).
- **`tailscale`**: through this project's own Tailscale container, defined in `compose.tailscale.yaml`, which the script adds automatically. Use it when the host is not on the tailnet (this Mac: the Tailscale app is off, AmneziaVPN carries traffic). The relay then has no direct internet; its only path out is the sidecar's proxy. Docker does not publish ports of containers on internal-only networks, so port 3000 moves to `sbx-app-port`. The existing `macmini-ts-test` container is unrelated: it only publishes hr-agents-hub into the tailnet and has no outbound proxy.

The Tailscale node (`TAILSCALE_HOSTNAME`, default `agent-sandbox`) logs in **once**. Its state lives in the Docker volume `agent-sandbox-tailscale-state`, which `reset` (`down -v`) does not delete; `check` uses the same volume. Before the stack starts, the script runs a throwaway login container on that volume:

- already logged in: it exits in a couple of seconds;
- `TAILSCALE_AUTHKEY_FILE` exists: it logs in with that auth key, passed over stdin (never mounted or stored in container config); the file can be deleted afterwards;
- otherwise: it prints a login link and waits up to 5 minutes while you open it in a browser.

After the first login:

- In the Tailscale admin console, disable key expiry for the `agent-sandbox` machine, otherwise it asks to log in again after the expiry period (180 days by default).
- The tailnet ACL must allow `agent-sandbox` to reach `MODEL_HOST:MODEL_PORT`. `up`, `start` and `check` probe this path and stop with an error if it fails.

To forget the node completely: `docker volume rm agent-sandbox-tailscale-state`, then remove the machine in the admin console.

The tailscale route needs PowerShell 7 (`pwsh`); Windows PowerShell 5.1 mangles the quotes in the login helper's arguments.

## Upgrading from qwen.ps1 (Windows)

The script, Compose project, volumes, container label and effort header were renamed: `qwen.ps1` → `sandbox.ps1`, services `agent`/`relay` → `sbx-agent`/`sbx-model-relay`, project `qwen-creative-task` → `agent-sandbox`, label `org.qwen.run` → `org.agent-sandbox.run`, header `X-Qwen-Effort` → `X-Model-Effort`, variables `QWEN_RUN_*`/`QWEN_WORK_DIR` → `SANDBOX_RUN_*`/`SANDBOX_WORK_DIR`. The new script does not see containers and volumes of the old project. Before switching, if the old environment still exists, save its report and remove it with the old script (`.\qwen.ps1 reset`), or remove it directly with `docker compose -p qwen-creative-task down -v` (its raw logs in the volumes are lost). Existing `runs/run_N` folders keep working.

## Getting started

```powershell
./sandbox.ps1 validate
./sandbox.ps1 check
./sandbox.ps1 up
```

Run `check` on first launch or after changes. It needs `APP_HOST_PORT` to be free. It uses a separate Compose project and a temporary `runs/smoke` folder, and removes its own containers, volumes and probe files. With a chromium task it also sends the model an image: expect `Vision OK` from a model with vision; `VISION UNAVAILABLE` is a warning, not a failure (see [Vision](#vision)).

`up` prepares the environment for a run. `start` runs the task; if needed it creates a new run folder and brings the environment up itself. Claude Code auto-approves tools inside the container. Output goes to the terminal as JSON lines.

```powershell
./sandbox.ps1 start -Task ./Tasks/task_web
```

Tasks live in [Tasks](Tasks/). `-Task` takes the path to a task folder; the default is `Tasks/task_web`. See [Task folders](#task-folders) for what a folder contains. For the terminal game:

```powershell
./sandbox.ps1 start -Task ./Tasks/task_game -Effort xhigh
```

To let the agent commit its work with git (local only), add `-Git`; to set a time budget in minutes, add `-Timer`; to have the main session do the work itself instead of only delegating it, add `-Agent general` (can still call workers) or `-Agent solo` (no subagents) (see [Coordinator and workers](#coordinator-and-workers)). All are optional and can be combined. A task can also set them as defaults in its `task.json`; a flag given on the command line wins:

```powershell
./sandbox.ps1 start -Task ./Tasks/task_game -Git
./sandbox.ps1 start -Task ./Tasks/task_game -Effort xhigh -Timer 30 -Git
```

## Task folders

```text
Tasks/<name>/
  Task.md            # instructions for the agent, in English (required)
  task.json          # options below (required; {} is valid)
  requirements.txt   # Python packages in pip format (required; may be empty)
  starter/           # optional: copied into the root of work/, committed with the run
  data/              # optional: copied to work/data/, not committed (datasets, databases)
  tests/             # optional: automatic tests, see Automatic tests
```

Any other name in the folder is an error, so typos like `Data/` or the old `requirements.md` are caught. `starter/` must not contain `data`, and neither folder may contain symlinks. `Task.md` should tell the agent about `/work/data` and the starter code; the harness prompt does not mention them.

`task.json` keys, all optional; unknown keys are an error:

| Key | Default | Meaning |
|---|---|---|
| `chromium` | `false` | Install Playwright's Chromium (Node.js and, if `playwright` is in requirements.txt, Python). |
| `apt` | `[]` | Extra Debian packages, e.g. `["graphviz", "libpq-dev"]`, installed before the pip packages. |
| `git` | `false` | Same as `-Git`. |
| `effort` | `"xhigh"` | Same as `-Effort`. |
| `agent` | `"coordinator"` | Same as `-Agent`: `"coordinator"` (delegates everything to workers), `"general"` (works directly and can call workers) or `"solo"` (works directly, no subagents). |
| `timer` | none | Same as `-Timer`, whole minutes. |
| `memory` | no limit | Memory limit of the agent container, e.g. `"8g"` (units `k`, `m`, `g`). |
| `cpus` | no limit | CPU limit, e.g. `4` or `1.5`. |
| `shm` | `"1g"` | Size of `/dev/shm` (Chromium and PyTorch data loaders use it). |
| `continue` | `null` | Start `work/` from an earlier run: `"run_5"` or `"last"`. See below. |
| `tests` | `null` | Tester options: `{"apt": [...], "timeout": 60, "testTimeout": 300}`. See [Automatic tests](#automatic-tests). |

The image options (`chromium`, `apt`) and limits are saved in `run.json`, and `up` on an existing run keeps them. Docker Desktop's own VM size (Settings → Resources) still caps memory and CPUs.

### Continuing an earlier run

With `"continue": "run_5"`, or `-Continue run_5` on the command line, the new run's `work/` begins as a copy of `runs/run_5/work`. One task builds something and a later task fixes or extends it. `"last"` means the newest run whose session started (prepared and failed builds are skipped); `-Continue none` starts empty even if `task.json` says otherwise. The flag applies only when a new run is created: by `start`, or by `up` when there is no run yet.

`work/` is filled in this order: the earlier run's `work/` → `starter/` on top (e.g. new failing tests or a bug report; a file with the same name replaces the old one) → `tests/visible/` into `work/tests` → `data/` into `work/data`. Everything is copied, including `.git` (with git enabled, the history continues), `work/data` and dependency folders such as `node_modules`. The earlier work was written by the agent, so the copy never follows symlinks: links are recreated as links with the same target, and FIFOs and other special files are skipped. `run.json` records `continuedFrom` (the actual run name, also when `last` was used) and that run's `taskSource`.

When the current task finishes, run `start` again with the parameters you want. The script saves the HTML report of the previous run, prepares the next `runs/run_N` folder and builds a clean environment from it. A second launch is refused while the agent is working. `./sandbox.ps1 build -Task ./Tasks/task_game` test-builds the selected task in a temporary context without recreating containers.

If the web app is running, open `http://APP_HOSTNAME:APP_HOST_PORT` with the values from `.env`; `up` and `start` print the exact address. Inside the container the app always listens on 3000, as the task requires; only the host side differs. If the agent stopped it, run `./sandbox.ps1 app` in another terminal. For the terminal game the same command starts the game interactively. Open the generated site in a separate browser profile with no signed-in accounts, and clear its site data between runs: every run uses the same address, so localStorage, IndexedDB and service workers of the previous app would otherwise carry over. A `*.localhost` name such as the default `sandbox.localhost` keeps its cookies apart from apps you open as plain `localhost` (cookies ignore the port). Chrome and Firefox resolve `*.localhost` to this machine by themselves; if a browser does not, use `http://127.0.0.1:APP_HOST_PORT`. The container's network restrictions do not apply to the host browser.

## Results and a new run

Each new run automatically gets a folder in [runs](runs/), for example:

```text
runs/run_2/
  work/            # project files, mounted as /work (starts with the task's starter/ and data/)
  TASK.md          # the selected task
  task.json        # the selected task options
  requirements.txt # the selected Python dependencies
  installed.txt    # Python package versions actually installed
  Dockerfile, compose.yaml, compose.tailscale.yaml, .dockerignore
  run.env          # settings snapshot, token redacted
  agent.cjs, relay.cjs, timer.py
  agents.json      # coordinator, worker, general and solo roles
  run.json         # parameters, image, times, deadline, status and the test summary
  events.jsonl     # Claude Code events
  responses.html   # self-contained HTML report of agent activity
  tests/, testkit/ # tester inputs: the task's test suites and the harness (tasks with tests only)
  test-results/    # results.json, per-suite pytest output, JUnit XML (tasks with tests only)
```

In git (see `.gitignore`), run folders are kept: the generated project, inputs, `run.json`, `run.env`, `responses.html` and `test-results/`. Raw logs are not: `events.jsonl`, and in older runs `responses/` and `claude/`. Neither is `work/data/`, the copy of the task's data. Neither are dependency and cache folders the agent creates in `work/` (`node_modules`, `.venv`, ...) or `*.log` files. The HTML report already contains the agent activity, including prompts and thinking, so check it before publishing a repository.

`runs/run_1` holds a finished run started before the switch to this layout, including the project, inputs and original logs. Run code from `work` inside the container. `./sandbox.ps1 logs` creates or refreshes the HTML report of the current run, including while the agent is working. The report and events may contain prompts and code.

- `./sandbox.ps1 stop` stops the project and keeps its state. Bring it back with `up`.
- `./sandbox.ps1 reset` saves the HTML report of the existing agent and removes the project's containers and volumes. Run folders are kept. The next `start` creates a new folder.

## Automatic tests

A task can grade the agent's work automatically. Tests run in `sbx-tester`, a separate container built from the agent image plus test-only tools the agent never gets (for example real git to compare `minigit` against, or real torch to compare an agent's numpy implementation against). It has no network and works on a private tmpfs copy of `work/`, so tests cannot change the run.

```text
Tasks/<name>/tests/
  hidden/            # pytest suite the agent never sees (not copied to work/, not in the agent image)
  visible/           # pytest suite copied to work/tests for the agent, graded from the task's pristine copy
  requirements.txt   # optional: pip packages for the tester only
```

At least one of `hidden/` and `visible/` is required. Options go in `task.json` under `tests`, all optional (unknown keys are an error):

| Key | Default | Meaning |
|---|---|---|
| `apt` | `[]` | Debian packages for the tester only, e.g. `["git"]`. |
| `timeout` | `60` | Time limit of the whole test run, minutes. Results of finished tests are kept when it hits. |
| `testTimeout` | `300` | Time limit of one test, seconds (pytest-timeout). |

The tester installs `pytest`, `pytest-timeout` and `tests/requirements.txt` with the agent image's package versions as constraints: a conflict fails the build instead of silently testing in a different environment.

**When tests run.**
- `start` and `up` build the tester and run a **preflight** before the session: every suite is collected, and a test that asks for a fixture nobody provides, or has a bad weight, stops the run (status `build_failed`). `build -Task ...` runs the same preflight.
- `start` grades the run when the session ends: completed, failed or timed out, but not after Ctrl+C. Grading happens before the HTML report is built. Failing tests don't change the exit code of `start`.
- `./sandbox.ps1 test` grades the current agent's run again: after you change the tests, or in the middle of a long session (it takes a snapshot of `work/`). `-Run run_N` or `-Run last` picks another run, using the tests saved in that run folder. The exit code is 0 if all tests passed, 1 if some failed, 2 on an error.

**Fixtures.** The tester runs pytest separately for each suite, `visible` first, from `work/` as the current directory (not on `sys.path`). Hidden suites automatically get these harness fixtures (`testkit/sbx_fixtures.py`):

| Fixture | Value |
|---|---|
| `work` | `Path("/work")`, the private copy of the agent's work |
| `suite_dir` | the suite folder, for test data shipped with the task |
| `clean_env` | a minimal environment: empty `HOME` in a temp dir, `LC_ALL=C`, `TZ=UTC`, no tester `PYTHONPATH` |
| `run_cmd(args, cwd, input=None, env=None, timeout=30, text=True)` | runs a program and returns `code`, `out`, `err`; a timeout or a missing program fails the test |

Task-specific fixtures go in the suite's `conftest.py`. Plain helper modules next to the tests can be imported by name.

**Rules for test authors.**
- Visible tests may use only pytest built-ins and their own `visible/conftest.py`: they must also run in the agent container, where the harness fixtures and test-only tools don't exist.
- Import the agent's code inside fixtures or tests, not at module import time, so collection works on an empty or partial `work/`. To import it in-process, add `/work` to `sys.path` in a fixture (`monkeypatch.syspath_prepend(work)`).
- Run the agent's programs in `tmp_path`, never in `/work`.
- `@pytest.mark.weight(n)` sets a test's share of the score (positive number, default 1).

**Results.** `runs/run_N/test-results/results.json` (schema 1):

```json
{"schema": 1, "task": "task_git", "run": "run_7", "status": "passed | failed | error | timeout",
 "startedAt": "...", "finishedAt": "...", "timeoutMinutes": 30, "testTimeoutSeconds": 60,
 "summary": {"total": 61, "passed": 40, "failed": 15, "errors": 6, "skipped": 0, "xfailed": 0, "xpassed": 0,
             "score": 70, "maxScore": 114, "ratio": 0.614},
 "suites": {"hidden": {"status": "ok | error | timeout", "exitCode": 1, "duration": 12.3, "...": "same counts"}},
 "tests": [{"id": "hidden/test_objects.py::test_hash_object_id[empty]", "suite": "hidden",
            "outcome": "passed | failed | error | skipped | xfailed | xpassed", "duration": 0.04, "weight": 2, "message": ""}]}
```

The score is the weight of passed tests out of the weight of all tests that weren't skipped or xfailed. Errors (for example a fixture that fails because the agent's program is missing) count as failures. `status` is `error` when a suite could not run (collection error, nothing collected) and `timeout` when the time limit was hit. The same folder holds `pytest-<suite>.txt` (console output), `<suite>.xml` (JUnit) and `<suite>.jsonl` (per-test records). `run.json` gets a `tests` summary, and `responses.html` shows the results and failed tests at the top.

## Changes to the drafts

- Only the current run's `runs/run_N/work` is mounted from the host. Don't keep personal files there. The script first collects build inputs in the run folder, then Docker uses that folder as the build context. The selected task is always baked into the image as `/TASK.md` with mode 0444, and its `task.json` as `/opt/task.json`. The task's `starter/` and `data/` are not part of the image: they are copied into `work/` on the host. Build files are limited by `.dockerignore`. Changes to the source folders in Tasks apply to later runs.
- The agent runs as UID 1000 with no capabilities, a read-only image filesystem and no network interfaces except loopback. Temporary files are on tmpfs; the home folder and Unix sockets are in Docker volumes.
- A relay container (`sbx-model-relay`) replaces the two TCP bridges. It accepts only `POST /v1/messages` from the agent, sets the model and sampling from `.env`, and adds the key from its own tmpfs. `up` passes the key over stdin; after a Docker restart, run `up` again. A reverse socket forwards connections to 127.0.0.1:3000 to the app. The agent gets a dummy token.
- The [claucal profile](../custom-code/claucal-profile-setup.md), [Claude Code settings](https://code.claude.com/docs/en/env-vars), [Strata](https://github.com/Niko1221/Strata) and the [local server configuration](../local-model/README.md) were used to connect. The model server (`MODEL_HOST:MODEL_PORT`) reports model qwen3.8-flash-next-coder-iq1_m and context 131072 (now `MODEL_*` in `.env`; the token, originally read from the claucal profile, is now `MODEL_AUTH_TOKEN` in `.env`).
- The [quantized model card](https://huggingface.co/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-Coder-GGUF) has no sampling recommendations of its own. Following the [Qwen model card](https://huggingface.co/Qwen/Qwen3.8-Flash-Next), the proxy sends temperature 1, top_p 0.95 and top_k 20; when thinking is explicitly disabled, 0.7, 0.80 and 20. These are set in `.env`. Whether Strata applies each parameter was not measured separately.

## Coordinator and workers

The task, app UI, agent communication and reports are in English. The main session runs with `--agents /opt/agents.json --agent coordinator`. Its [profile](agents.json) allows Agent(worker), Read, Glob and Grep. Separate worker calls handle the idea, the implementation and independent verification. Only workers have Write, Edit and Bash. All of them use the same model and a shared /work. The coordinator checks results and requests fixes. See the [Claude Code docs](https://code.claude.com/docs/en/sub-agents).

With `-Agent general` (or `"agent": "general"` in `task.json`) the main session has both sets of tools: Agent(worker), Read, Write, Edit, Glob, Grep and Bash. It decides itself what to do directly and what to give to workers. Workers cannot call further subagents. The start prompt and the git and timer instructions are worded for this. A `Task.md` that tells the main session to delegate all work (like the coordinator section in `TASK_EXAMPLE`) contradicts this role, so remove or reword that section.

With `-Agent solo` (or `"agent": "solo"` in `task.json`) the main session runs with `--agent solo` instead: Read, Write, Edit, Glob, Grep and Bash, no Agent tool, and a start prompt that tells it to do the work itself (the git and timer instructions are worded for it, not for workers). The task's `Task.md` should not ask for delegation then. The role is saved as `agent` in `run.json`; runs from before this setting have no entry and used the coordinator.

`check` asks the coordinator to delegate writing a probe file and looks for an Agent call in the event stream. The real task is not run. These roles control Claude Code's tools; the boundary to the host is enforced by Docker.

## Python

The /opt/venv virtual environment is already on PATH for python, python3 and pip. The packages to install come from `requirements.txt` in the selected task folder. It is copied to `runs/run_N/requirements.txt` and used for the build. The [web task](Tasks/task_web/requirements.txt) provides web frameworks, scientific computing, visualization, document processing and other libraries. FFmpeg, SQLite, ripgrep and jq are part of the base image; Chromium only when `task.json` has `"chromium": true` (the web task does; the game and git tasks don't). Other Debian packages go in `apt` in `task.json`.

The [game requirements](Tasks/task_game/requirements.txt) also include `prompt-toolkit`, `pexpect` and `pytest-timeout`. NumPy, SciPy, pandas and the Python standard library are available for simulations.

To see the exact versions in the current image and check dependencies:

```powershell
docker compose exec -T sbx-agent cat /opt/installed.txt
docker compose exec -T sbx-agent python -m pip check
```

## Vision

Whether the agent can look at images depends on the model and its server: qwen4 can; qwen3.8 on Strata with VISION=off cannot, and a request with a PNG returns HTTP 400. `Task.md` should tell the agent which case applies: whether to open and judge its own screenshots, or not to take them at all.

## Effort level and response logging

By default `start` passes xhigh. For another level run, for example, `./sandbox.ps1 start -Effort high`. Available: low, medium, high, xhigh and max. The [Claude Code option](https://code.claude.com/docs/en/cli-reference) applies to the session; the proxy passes `output_config.effort` to Strata for all of its requests. high and xhigh were tested. The server may map different values to the same mode. A distinct reasoning depth per level is not confirmed.

The optional `-Timer` parameter sets a total time budget in whole minutes for any task, e.g. `./sandbox.ps1 start -Task ./Tasks/task_game -Timer 30`. The clock starts when Claude Code starts. The coordinator receives the deadline and a Bash command to check the remaining seconds through a worker, passes them to all workers and plans work leaving time for verification and the report. At the deadline the Claude Code process and its children are killed, logs are saved and the script returns exit code 124. The container keeps running. Without `-Timer` (or `timer` in `task.json`) no time budget is added.

The optional `-Git` switch gives the agent git, e.g. `./sandbox.ps1 start -Task ./Tasks/task_game -Git`. The agent image keeps git with the identity `sandbox-agent <agent@sandbox.local>`, `/work` is initialised as a repository on branch `main`, and the coordinator is told to have workers commit after each stage. Commits are local only: the agent has no network and no credentials, so nothing is pushed. To get the history on the host, use `git clone ./runs/run_N/work` or `git fetch ./runs/run_N/work`. Without `-Git` (or `"git": true` in `task.json`), git is removed from the agent image. The setting is saved as `git` in `run.json`, and `up` on an existing run keeps it. If `work/data` exists, it is added to the agent repository's `.git/info/exclude`. Note: a `runs/run_N/work/.git` folder makes this repository record `work/` as an embedded repository (a commit pointer, not the files), so deal with it before committing the run folder.

During a run, Claude Code events are written to `runs/run_N/events.jsonl`, except the intermediate `thinking_tokens` counters. Proxy responses and Claude Code logs are stored in Docker volumes. When the task finishes, on `./sandbox.ps1 logs` and before a reset, a separate temporary container reads both volumes and the event file read-only and builds `responses.html` in the run folder. Raw logs stay in Docker until the volumes are reset. If report generation fails, the previous HTML and the volumes are kept. Authorization headers are not written to the response log.

## Viewing agent activity

After the task finishes, open the report of that run. While the agent is working you can refresh it manually:

```powershell
./sandbox.ps1 logs
Invoke-Item ./runs/run_2/responses.html
```

For an old run with raw log folders you can build the HTML on the host by hand (needs Python 3.9+):

```powershell
python ./responses_html.py ./runs/run_1
Invoke-Item ./runs/run_1/responses.html
```

The script reads `responses/*.sse`, `*.json` and `*.thinking.txt`. If `events.jsonl` and Claude Code logs are present, it links responses to agents and to tool call results. The report shows a sequential feed of messages, thinking, tool calls and their results, with full-text search and filters by agent and tool. Thinking, arguments and full command output expand inline. Images the agent opened are shown in place (click for full size); each one is stored once. Responses that can't be linked to an agent appear under Unknown agent.

`responses.html` opens locally in a browser. All report data is embedded in the HTML; no extra packages or web server are needed. Automatic generation uses Python from the Docker image; Python on the host is only needed to convert old logs by hand. The `-o` option sets a different output path.

## Acceptance results

These were recorded on Windows, before the macOS adaptation, the move of settings to `.env` and the rename (the script was `qwen.ps1`, the Compose project `qwen-creative-task`, the smoke page text `QWEN-SMOKE`).

- `check` and `check -Effort high` passed with the expected vision warning. Claude Code 2.1.354 called Agent, the worker ran Write, the coordinator verified the result with Read. On Windows probe.txt contained OK and probe.png was 6629 bytes, both owned by the Windows user. The second test saved five response blocks in separate thinking files.
- check.cjs verified loopback only, no writes to /TASK.md and /opt, and no /mnt/c, Docker socket or secret. DNS for example.com and host.docker.internal returned EAI_AGAIN; 1.1.1.1:443, the Windows machine's LAN address on port 445 and the model server returned ENETUNREACH. Writes to /tmp were temporary.
- Python 3.11.2, 192 distributions including dependencies, pip check clean. Python and Node.js 22.24.0 opened the page in Chromium. curl.exe on Windows got the smoke page from localhost:3000.
- `docker inspect` of the agent container confirmed UID 1000, privileged=false, network=none, read-only root, all capabilities dropped and the Windows work folder as the only bind mount. `docker compose ps` showed only 127.0.0.1:3000 published. Probe volumes were removed; /work and /home/node/.claude were empty.
- Not verified: the task itself, every possible package import, and the full cycle of exporting a real run and resetting. No separate CPU, memory, process or disk quotas are set for the agent. The agent can modify or delete anything in work. Don't run generated commands on the host.

### macOS (Docker Desktop 29.6.2, arm64, `MODEL_ROUTE=tailscale`)

- `./sandbox.ps1 check` passed (exit 0), including when started from a lower-case `~/projects` path. The agent image builds for arm64: Claude Code 2.1.355, Python 3.11.2, Node.js 22.24.0, 192 Python distributions, `pip check` clean; Chromium works from Python and Node.js.
- Tailscale: the sandbox node logged in once through the browser link; later runs reported `node already logged in`. The relay reached the model server through the sidecar (`HTTP 404` on `/`, i.e. the server answered).
- Isolation from the agent: example.com and host.docker.internal EAI_AGAIN; 1.1.1.1:443 and the model server `MODEL_HOST:MODEL_PORT` ENETUNREACH; `sbx-ts-egress:1055` EAI_AGAIN; no `/mnt/c`, `/Users`, `/Volumes`, `/host_mnt`, Docker socket or token. Separately: the relay has no direct internet (ENETUNREACH, EAI_AGAIN) and `sbx-app-port` cannot reach the proxy.
- Claude Code through the local model: the coordinator called Agent, the worker ran Write, the coordinator verified with Read and answered DONE; the relay logged 11 responses at effort xhigh and 5 thinking files; the HTML report was built. `probe.txt` (2 bytes) and `probe.png` (7076 bytes) appeared on the Mac owned by the Mac user. `curl` on the Mac got the smoke page from localhost:3000.
- Vision: the expected VISION UNAVAILABLE warning (server started without the vision encoder).
- After each run the smoke project removed its containers, volumes and `runs/smoke`; the Tailscale state volume stayed.
