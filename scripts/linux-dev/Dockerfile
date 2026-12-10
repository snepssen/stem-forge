# Linux build/test environment for Stem Forge's Phase 0 spike: Swift 6.4 on
# Ubuntu 24.04 (what Voice Forge's linux workflow uses), GTK4 + libadwaita,
# a PulseAudio server with a null sink so miniaudio has a real audio server
# to be paced by, and xvfb to open the window without a display.
FROM swift:6.4-noble
RUN apt-get update -q && apt-get install -y -q --no-install-recommends \
      libgtk-4-dev libadwaita-1-dev xvfb xauth python3 python3-venv pulseaudio pulseaudio-utils \
    && rm -rf /var/lib/apt/lists/*
# The worker's pinned environment (Phase 1), CPU-only PyTorch. Build with the
# repository as context:  docker build -f scripts/linux-dev/Dockerfile .
COPY worker/requirements-linux-aarch64.lock worker/requirements-linux-x86_64.lock /opt/worker/
RUN python3 -m venv /opt/worker/.venv \
    && /opt/worker/.venv/bin/pip install --no-cache-dir --require-hashes \
         --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple \
         -r /opt/worker/requirements-linux-$(uname -m).lock
# Development: GTK's Broadway backend (gtk4-broadwayd) draws the window into a
# web page, so the GTK app can be seen and driven from a Mac's browser
# (scripts/linux-dev/run-gtk.sh). Fonts and icons so it looks as on a desktop.
RUN apt-get update -q && apt-get install -y -q --no-install-recommends \
      libgtk-4-bin adwaita-icon-theme librsvg2-common fonts-cantarell fonts-dejavu-core ffmpeg \
    && rm -rf /var/lib/apt/lists/*
# Development only: a virtual X display with exact input (scripts/linux-dev/x.sh).
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends xvfb xdotool x11-utils imagemagick && rm -rf /var/lib/apt/lists/*
