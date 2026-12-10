#!/usr/bin/env bash
# Builds the Linux tarball: build/stem-forge-<version>-linux-<arch>.tar.gz.
#
#   scripts/linux/package.sh [x86_64|aarch64] [--test]    (default x86_64)
#
# --test runs the test suite in the same container first (the release does).
#
# Runs in Docker (on a Mac, x86_64 runs through Rosetta). The Swift runtime
# is linked statically (Apache-2.0); GTK, libadwaita and glibc come from the
# user's system or GNOME's runtime (see packaging/linux/stem-forge).
set -euo pipefail
cd "$(dirname "$0")/../.."
ARCH=${1:-x86_64}
TEST=false; [ "${2:-}" = --test ] && TEST=true
case "$ARCH" in x86_64) PLATFORM=linux/amd64 ;; aarch64) PLATFORM=linux/arm64 ;; *) echo "x86_64 or aarch64"; exit 1 ;; esac
VERSION=$(sed -n 's/.*appVersion: String { "\(.*\)" }.*/\1/p' Sources/StemForgeKit/Project.swift)
IMAGE=stemforge-linux-build-$ARCH
NAME=stem-forge-$VERSION-linux-$ARCH

# The legacy builder treats a cached base image as current whatever its
# architecture, so take the base from Docker Hub's per-architecture repository.
case "$ARCH" in x86_64) BASE=amd64/swift:6.4-noble ;; aarch64) BASE=arm64v8/swift:6.4-noble ;; esac
docker pull -q --platform $PLATFORM $BASE >/dev/null
docker build -q --platform $PLATFORM --build-arg BASE=$BASE -t $IMAGE -f scripts/linux/Dockerfile.build scripts/linux
[ "$(docker image inspect -f '{{.Architecture}}' $IMAGE)" = "$([ $ARCH = x86_64 ] && echo amd64 || echo arm64)" ] || { echo "built the wrong architecture"; exit 1; }
mkdir -p build
docker run --rm --platform $PLATFORM -v "$PWD":/src:ro -v sf-build-$ARCH:/build -v "$PWD/build":/out $IMAGE bash -euo pipefail -c "
  mkdir -p /work && cd /work
  tar -C /src --exclude=./.spike --exclude=./.build --exclude=./build --exclude=./worker/.venv --exclude=./.git -cf - . | tar -xmf -     # fresh timestamps: a release is always a clean build
  rm -rf /build/*
  if $TEST; then swift test --scratch-path /build 2>&1 | tail -5; fi
  swift build -c release --static-swift-stdlib --scratch-path /build --product StemForgeGTK 2>&1 | grep -E 'error|warning: unre|Compiling|Build' | tail -3
  swift build -c release --static-swift-stdlib --scratch-path /build --product stemforge 2>&1 | grep -E 'error|Build' | tail -2
  BIN=\$(swift build -c release --scratch-path /build --show-bin-path)
  D=/tmp/$NAME; rm -rf \$D; mkdir -p \$D/bin \$D/worker \$D/scripts \$D/share/applications \$D/share/icons/hicolor/scalable/apps \$D/share/icons/hicolor/256x256/apps
  cp \$BIN/StemForgeGTK \$BIN/stemforge \$D/bin/
  strip \$D/bin/StemForgeGTK \$D/bin/stemforge
  cp -R \$BIN/StemForge_StemForgeKit.bundle \$D/bin/
  cp worker/main.py worker/requirements-linux-$ARCH.lock \$D/worker/
  rsync -a --exclude __pycache__ worker/stemforge_worker \$D/worker/
  cp scripts/setup-worker.sh \$D/scripts/
  cp packaging/linux/stem-forge packaging/linux/install-desktop.sh \$D/
  cp packaging/linux/net.snepssen.StemForge.desktop \$D/share/applications/
  cp packaging/icon/stem-forge.svg \$D/share/icons/hicolor/scalable/apps/net.snepssen.StemForge.svg
  cp packaging/icon/stem-forge-256.png \$D/share/icons/hicolor/256x256/apps/net.snepssen.StemForge.png
  cp packaging/linux/README.txt LICENSE \$D/
  chmod +x \$D/stem-forge \$D/install-desktop.sh \$D/scripts/setup-worker.sh
  echo '--- linked libraries (from the system or the GNOME runtime):'
  ldd \$D/bin/StemForgeGTK | awk '{print \$1}' | grep -v -E '^(linux-vdso|/lib)' | tr '\n' ' '; echo
  tar -C /tmp -czf /out/$NAME.tar.gz $NAME
"
ls -lh "build/$NAME.tar.gz"
