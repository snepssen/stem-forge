#!/bin/sh
# Stem Forge installer, macOS and Linux.
#
#   curl -fsSL https://raw.githubusercontent.com/snepssen/stem-forge/main/install.sh | sh
#
# Read it before you run it; piping a remote script into a shell is exactly the
# thing worth being suspicious of:
#
#   curl -fsSL https://raw.githubusercontent.com/snepssen/stem-forge/main/install.sh | less
#
# What it does, in order:
#   1. asks GitHub for the latest release and downloads the one build for this
#      machine, checked against the SHA256SUMS published with it;
#   2. installs it: /Applications (or ~/Applications) on a Mac,
#      ~/.local/share/stem-forge/app with a `stem-forge` command and an app-menu
#      entry on Linux;
#   3. on Linux, checks for GTK 4 and libadwaita, and if they are missing offers
#      GNOME's Flatpak runtime (per user, no sudo);
#   4. asks before building the separation worker's Python environment, the one
#      large download (PyTorch and its pinned, hashed dependencies), with a copy
#      of uv pinned and checked here, beside your models.
# It never asks for sudo and writes nowhere but the paths it prints.
#
# STEMFORGE_WORKER=yes|no answers step 4 without asking. STEMFORGE_FROM=DIR
# takes the build and SHA256SUMS from a folder instead of GitHub (for testing
# a build before it is released); everything after that is the same.
set -eu

REPO="snepssen/stem-forge"
API="https://api.github.com/repos/$REPO/releases/latest"
UV_VERSION="0.10.5"

say()  { printf '  %s\n' "$*"; }
die()  { printf '\n  %s\n\n  If this looks like a bug: https://github.com/%s/issues or https://t.me/snepssen\n\n' "$*" "$REPO" >&2; exit 1; }
# A question, answered from the terminal even when this script arrives on stdin.
ask()  {
  if [ -r /dev/tty ] && [ -w /dev/tty ]; then
    printf '  %s ' "$1" > /dev/tty; read -r reply < /dev/tty || reply=""
  else reply=""; fi
  case "$reply" in [Nn]*) return 1 ;; *) return 0 ;; esac
}
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

printf '\n  Stem Forge\n\n'

# ---------------------------------------------------------------- this machine
os=$(uname -s); arch=$(uname -m)
case "$os-$arch" in
  Darwin-arm64)                    pattern="macOS.zip";              uvt=aarch64-apple-darwin;      uvsum=796c2d264c6aba3e1179249438a9fa2fe64140748f0e5b6681e38218ab6238f1 ;;
  Linux-x86_64|Linux-amd64)        pattern="linux-x86_64.tar.gz";    uvt=x86_64-unknown-linux-gnu;  uvsum=bcb127225873baa5ebd23cf09f29996cc97c1091830c9933e2e320bf1429a584 ;;
  Linux-aarch64|Linux-arm64)       pattern="linux-aarch64.tar.gz";   uvt=aarch64-unknown-linux-gnu; uvsum=dfa82b047456c646c50ba769af81a6b7ba20aaf5feee96e61554861db8db5809 ;;
  Darwin-*) die "The Mac build is Apple Silicon only; there is no Intel build to install." ;;
  *) die "No build for $os $arch. This installer covers macOS (Apple Silicon) and Linux (x86-64, arm64); Windows has install.ps1." ;;
esac
say "system:   $os $arch"
command -v curl >/dev/null 2>&1 || die "curl is needed and was not found."
command -v tar  >/dev/null 2>&1 || die "tar is needed and was not found."

if [ "$os" = Darwin ]; then data="$HOME/Library/Application Support/Stem Forge"
else data="${XDG_DATA_HOME:-$HOME/.local/share}/stem-forge"; fi

# --------------------------------------------------------------- the release
tmp=$(mktemp -d) || die "Could not make a temporary directory."
trap 'rm -rf "$tmp"' EXIT INT TERM
if [ -n "${STEMFORGE_FROM:-}" ]; then
  file=$(cd "$STEMFORGE_FROM" && ls | grep -- "$pattern" | head -1)
  [ -n "$file" ] || die "No build for $os $arch in $STEMFORGE_FROM."
  say "release:  local, $STEMFORGE_FROM"
  cp "$STEMFORGE_FROM/$file" "$tmp/$file"
  cp "$STEMFORGE_FROM/SHA256SUMS" "$tmp/SHA256SUMS" 2>/dev/null || die "No SHA256SUMS in $STEMFORGE_FROM."
  say "file:     $file"
else
  json=$(curl -fsSL "$API" 2>/dev/null) || die "Could not reach GitHub's release list."
  tag=$(printf '%s' "$json" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1)
  [ -n "$tag" ] || die "No published release yet."
  say "release:  $tag"
  urls=$(printf '%s' "$json" | sed -n 's/.*"browser_download_url": *"\([^"]*\)".*/\1/p')
  url=$(printf '%s\n' "$urls" | grep -- "$pattern" | head -1)
  [ -n "$url" ] || die "Release $tag has no build for $os $arch."
  sums=$(printf '%s\n' "$urls" | grep 'SHA256SUMS' | head -1)
  file=$(basename "$url")
  say "file:     $file"
  printf '  downloading… '
  curl -fsSL -o "$tmp/$file" "$url" || die "Download failed."
  printf 'done (%s)\n' "$(du -h "$tmp/$file" | cut -f1 | tr -d ' ')"
  [ -n "$sums" ] && curl -fsSL -o "$tmp/SHA256SUMS" "$sums" || die "Release $tag has no SHA256SUMS, so the download cannot be checked. Nothing was installed."
fi

# A mismatch means the file is not the one that was built: a stop, not a warning.
want=$(grep -F "$file" "$tmp/SHA256SUMS" | awk '{print $1}' | head -1)
[ -n "$want" ] || die "$file is not listed in SHA256SUMS. Nothing was installed."
got=$(sha256 "$tmp/$file")
[ "$want" = "$got" ] || die "Checksum mismatch: expected $want, got $got. Nothing was installed."
say "checksum: verified"

# ------------------------------------------------------------------ install
if [ "$os" = Darwin ]; then
  dest=/Applications; [ -w "$dest" ] || dest="$HOME/Applications"
  mkdir -p "$dest"
  ditto -x -k "$tmp/$file" "$tmp/x" || die "Could not unpack the archive."
  [ -d "$tmp/x/Stem Forge.app" ] || die "No Stem Forge.app inside the archive."
  rm -rf "$dest/Stem Forge.app"
  mv "$tmp/x/Stem Forge.app" "$dest/Stem Forge.app"
  # The app is signed ad-hoc, not notarised, so Gatekeeper would refuse it
  # with no obvious way past. Clearing the download flag is what right-click,
  # Open would otherwise do. Said here rather than done quietly.
  xattr -dr com.apple.quarantine "$dest/Stem Forge.app" 2>/dev/null || true
  say "app:      $dest/Stem Forge.app (download flag cleared: signed ad-hoc, not notarised)"
  setup="$dest/Stem Forge.app/Contents/Resources/scripts/setup-worker.sh"
  run="open \"$dest/Stem Forge.app\""
else
  app="$data/app"; bin="$HOME/.local/bin"
  rm -rf "$app"; mkdir -p "$app" "$bin"
  tar -xzf "$tmp/$file" -C "$app" --strip-components=1 || die "Could not unpack the archive."
  [ -x "$app/stem-forge" ] || die "No stem-forge launcher inside the archive."
  ln -sf "$app/stem-forge" "$bin/stem-forge"
  "$app/install-desktop.sh" >/dev/null 2>&1 && say "menu:     added Stem Forge to your apps" || true
  say "app:      $app"
  setup="$app/scripts/setup-worker.sh"
  case ":$PATH:" in *":$bin:"*) run="stem-forge" ;; *) run="$bin/stem-forge   ($bin is not on your PATH)" ;; esac

  # GTK 4 and libadwaita: the system's, or GNOME's Flatpak runtime.
  if ldd "$app/bin/StemForgeGTK" 2>/dev/null | grep -q "not found"; then
    missing=$(ldd "$app/bin/StemForgeGTK" | awk '/not found/{print $1}' | tr '\n' ' ' | sed 's/ $//')
    have_runtime=false
    if command -v flatpak >/dev/null 2>&1 && flatpak list --runtime --columns=application,branch 2>/dev/null \
         | awk '$1 == "org.gnome.Platform" && $2 ~ /^[0-9]+$/ && $2 >= 46 { f=1 } END { exit !f }'; then
      have_runtime=true
    fi
    if $have_runtime; then
      say "window:   this system lacks $missing; Stem Forge will use GNOME's Flatpak runtime, already installed"
    elif command -v flatpak >/dev/null 2>&1; then
      say "window:   this system lacks $missing"
      if ask "Install GNOME's Flatpak runtime for your user (no sudo, about 1 GB from Flathub)? [Y/n]"; then
        flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
        flatpak install --user -y --noninteractive flathub org.gnome.Platform//50 || die "The runtime did not install."
      else
        say "          later: flatpak install --user flathub org.gnome.Platform//50"
      fi
    else
      say "window:   this system lacks $missing. Install GTK 4 and libadwaita from your"
      say "          distribution (Debian/Ubuntu: sudo apt install libgtk-4-1 libadwaita-1-0;"
      say "          Fedora: sudo dnf install gtk4 libadwaita), or Flatpak and GNOME's runtime."
    fi
  fi
fi

# ------------------------------------------------------------ the worker
# Separation and analysis run in a Python worker. Its environment is built
# here once, beside your models, so updating the app keeps it.
worker="$data/worker-env"
build_worker=${STEMFORGE_WORKER:-ask}
if [ "$build_worker" = ask ]; then
  if [ -x "$worker/bin/python" ]; then build_worker=yes   # only updates if the lockfile changed
  elif ask "Set up separation now? It downloads PyTorch and its dependencies, a few hundred MB. [Y/n]"; then build_worker=yes
  else build_worker=no; fi
fi
if [ "$build_worker" = yes ]; then
  tools="$data/tools/uv-$UV_VERSION"
  if [ ! -x "$tools/uv" ]; then
    printf '  uv %s… ' "$UV_VERSION"
    curl -fsSL -o "$tmp/uv.tar.gz" "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-$uvt.tar.gz" || die "Could not download uv."
    [ "$(sha256 "$tmp/uv.tar.gz")" = "$uvsum" ] || die "uv's checksum does not match the one pinned in this script. Nothing more was installed."
    mkdir -p "$tools" && tar -xzf "$tmp/uv.tar.gz" -C "$tools" --strip-components=1
    printf 'verified\n'
  fi
  say "worker:   building $worker"
  UV="$tools/uv" UV_PYTHON_INSTALL_DIR="$data/python" UV_PYTHON_PREFERENCE=only-managed \
    UV_CACHE_DIR="$tmp/uv-cache" UV_LINK_MODE=copy "$setup" --into "$worker" 2>&1 | sed 's/^/            /'
  # sh has no pipefail: the stamp is written only when the build succeeded.
  [ -f "$worker/.stemforge-lock" ] || die "The worker's environment did not build. Run the installer again to retry."
else
  say "worker:   not set up. Separation needs it; run the installer again when you want it."
fi

printf '\n  Installed. Start it with: %s\n' "$run"
printf '  Separation models are not included: open Components in the app and download the ones you want.\n'
printf '  Your data stays in %s.\n\n' "$data"
printf '  Something broken? https://github.com/%s/issues, https://t.me/snepssen or snepssen@proton.me\n\n' "$REPO"
