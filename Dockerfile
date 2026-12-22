FROM node:22-bookworm AS base
RUN mkdir /links && chown node:node /links
USER node

FROM base AS relay
COPY relay.cjs /opt/relay.cjs
CMD ["node", "/opt/relay.cjs"]

FROM base AS agent
USER root
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright NODE_PATH=/usr/local/lib/node_modules
RUN apt-get update && apt-get install -y --no-install-recommends python3 ripgrep jq fonts-dejavu-core \
 && npm install -g @anthropic-ai/claude-code playwright \
 && mkdir -p /ms-playwright /work /home/node/.claude && chown node:node /work /home/node/.claude
# Chromium is installed only for tasks with "chromium": true in task.json (sandbox.ps1 passes the build arg).
ARG AGENT_CHROMIUM=1
RUN if [ "$AGENT_CHROMIUM" = 1 ]; then playwright install --with-deps chromium; fi \
 && chmod -R a+rX /ms-playwright
ENV VIRTUAL_ENV=/opt/venv PATH="/opt/venv/bin:${PATH}" PYTHONDONTWRITEBYTECODE=1
RUN apt-get update && apt-get install -y --no-install-recommends python3-venv ffmpeg libsndfile1 libcairo2 sqlite3 \
 && python3 -m venv /opt/venv \
 && python -m pip install --no-cache-dir --upgrade pip && rm -rf /var/lib/apt/lists/*
# Extra Debian packages from task.json "apt" (names are validated by sandbox.ps1). Before pip, so builds can use them.
ARG AGENT_APT=
RUN if [ -n "$AGENT_APT" ]; then \
      apt-get update && apt-get install -y --no-install-recommends $AGENT_APT && rm -rf /var/lib/apt/lists/*; \
    fi
COPY requirements.txt /opt/requirements.txt
RUN python -m pip install --no-cache-dir --prefer-binary -r /opt/requirements.txt \
 && python -m pip check && python -m pip freeze > /opt/installed.txt \
 && if [ "$AGENT_CHROMIUM" = 1 ] && python -c 'import importlib.util; raise SystemExit(importlib.util.find_spec("playwright") is None)'; then PLAYWRIGHT_SKIP_BROWSER_GC=1 python -m playwright install chromium --only-shell; fi \
 && chmod -R a+rX /ms-playwright
# git comes with the base image. -Git or "git": true in task.json keeps it (local commits only: the agent has no network); otherwise it is removed.
ARG AGENT_GIT=0
RUN if [ "$AGENT_GIT" = 1 ]; then \
      printf '[user]\n\tname = sandbox-agent\n\temail = agent@sandbox.local\n[init]\n\tdefaultBranch = main\n[safe]\n\tdirectory = /work\n' > /etc/gitconfig; \
    else \
      apt-get purge -y git && ! command -v git; \
    fi
COPY --chmod=0444 TASK.md /TASK.md
COPY --chmod=0444 task.json /opt/task.json
COPY agent.cjs agents.json timer.py /opt/
USER node
WORKDIR /work
RUN HOME=/tmp claude --version \
 && if [ "$AGENT_CHROMIUM" = 1 ]; then node -e "require('playwright').chromium.launch().then(b=>b.close())"; fi
CMD ["node", "/opt/agent.cjs"]

# Tester: grades work/ with the task's tests/ (testkit/run.py). Built only for tasks with a tests/ folder; never runs
# the model. It adds test-only tools (task.json "tests.apt", tests/requirements.txt) that the agent never gets.
# Package versions of the agent image are kept as constraints, so the tests see the agent's environment.
FROM agent AS tester
USER root
ARG TESTER_APT=
RUN if [ -n "$TESTER_APT" ]; then \
      apt-get update && apt-get install -y --no-install-recommends $TESTER_APT && rm -rf /var/lib/apt/lists/*; \
    fi
COPY tests/ /opt/tests/
COPY testkit/ /opt/testkit/
RUN grep -E '^[A-Za-z0-9._-]+==' /opt/installed.txt > /tmp/constraints.txt \
 && set -- pytest pytest-timeout \
 && if [ -f /opt/tests/requirements.txt ]; then set -- "$@" -r /opt/tests/requirements.txt; fi \
 && python -m pip install --no-cache-dir --prefer-binary -c /tmp/constraints.txt "$@" \
 && python -m pip check && python -m pip freeze > /opt/tester-installed.txt && rm /tmp/constraints.txt \
 && chmod -R a+rX,a-w /opt/tests /opt/testkit \
 && mkdir -p /mnt/work /results
ENV PYTHONPATH=/opt/testkit
USER node
WORKDIR /work
CMD ["python", "-P", "/opt/testkit/run.py"]
