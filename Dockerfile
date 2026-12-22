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
 && playwright install --with-deps chromium \
 && chmod -R a+rX /ms-playwright \
 && mkdir -p /work /home/node/.claude && chown node:node /work /home/node/.claude
ENV VIRTUAL_ENV=/opt/venv PATH="/opt/venv/bin:${PATH}" PYTHONDONTWRITEBYTECODE=1
RUN apt-get update && apt-get install -y --no-install-recommends python3-venv ffmpeg libsndfile1 libcairo2 sqlite3 \
 && python3 -m venv /opt/venv \
 && python -m pip install --no-cache-dir --upgrade pip && rm -rf /var/lib/apt/lists/*
COPY requirements.txt /opt/requirements.txt
RUN python -m pip install --no-cache-dir --prefer-binary -r /opt/requirements.txt \
 && python -m pip check && python -m pip freeze > /opt/installed.txt \
 && if python -c 'import importlib.util; raise SystemExit(importlib.util.find_spec("playwright") is None)'; then PLAYWRIGHT_SKIP_BROWSER_GC=1 python -m playwright install chromium --only-shell; fi \
 && chmod -R a+rX /ms-playwright
# git comes with the base image. sandbox.ps1 -Git keeps it (local commits only: the agent has no network); otherwise it is removed.
ARG AGENT_GIT=0
RUN if [ "$AGENT_GIT" = 1 ]; then \
      printf '[user]\n\tname = sandbox-agent\n\temail = agent@sandbox.local\n[init]\n\tdefaultBranch = main\n[safe]\n\tdirectory = /work\n' > /etc/gitconfig; \
    else \
      apt-get purge -y git && ! command -v git; \
    fi
COPY --chmod=0444 TASK.md /TASK.md
COPY agent.cjs agents.json timer.py /opt/
USER node
WORKDIR /work
RUN HOME=/tmp claude --version && node -e "require('playwright').chromium.launch().then(b=>b.close())"
CMD ["node", "/opt/agent.cjs"]
