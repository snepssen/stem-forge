# Linux build/test environment for Stem Forge's Phase 0 spike: Swift 6.4 on
# Ubuntu 24.04 (what Voice Forge's linux workflow uses), GTK4 + libadwaita,
# a PulseAudio server with a null sink so miniaudio has a real audio server
# to be paced by, and xvfb to open the window without a display.
FROM swift:6.4-noble
RUN apt-get update -q && apt-get install -y -q --no-install-recommends \
      libgtk-4-dev libadwaita-1-dev xvfb xauth python3 pulseaudio pulseaudio-utils \
    && rm -rf /var/lib/apt/lists/*
