Stem Forge for Linux
====================

Start:            ./stem-forge
Add to your apps: ./install-desktop.sh
Command line:     ./stem-forge cli --help

The window needs GTK 4 and libadwaita. Most GNOME-based systems have both.
Where libadwaita is missing (SteamOS, for one), Stem Forge runs inside
GNOME's Flatpak runtime instead; install it once with

    flatpak install flathub org.gnome.Platform//50

Separation needs the worker's Python environment. Build it once with

    scripts/setup-worker.sh

That step downloads Python packages (PyTorch's CPU build and its pinned,
hashed dependencies). It needs uv (https://docs.astral.sh/uv/), which
also fetches Python 3.12, or Python 3.12 itself. Stem Forge itself never installs anything; it goes
online only when you download a model, and for the model-list check at
start, which you can turn off in Settings.

ffmpeg is optional and always your own copy: Stem Forge looks for it in the
usual places and runs it as a separate program.

MIT licence (LICENSE). No telemetry, no auto-update.
