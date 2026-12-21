#!/usr/bin/env bash
# Builds an app in the espressif/idf Docker image, so you don't need ESP-IDF
# installed, and merges it into one file to flash.
#
#   scripts/docker-build.sh [app]          (default: kaffi)
#
# 1. Makes the app's SF fonts on this Mac (they're Apple's, so they can only
#    be made here; see scripts/gen_fonts.py).
# 2. Builds in Docker, in apps/<app>/build/docker (separate from a native
#    build/ so the two never share a CMake cache or sdkconfig).
# 3. Merges bootloader, partition table, OTA data and app into
#    apps/<app>/build/docker/<app>-merged.bin.
#
# Docker on a Mac can't reach USB, so flash from the Mac itself. The merged
# image goes at 0x0 and wipes the knob's settings (Wi-Fi, office, unsent
# taps), which suits a new knob:
#   uvx esptool --chip esp32s3 write-flash 0x0 apps/<app>/build/docker/<app>-merged.bin
# or from Chrome at https://espressif.github.io/esptool-js/ (address 0x0).
# To update a knob and keep its settings, flash the parts instead:
#   cd apps/<app>/build/docker && uvx esptool --chip esp32s3 write-flash @flash_args
# If it finds the wrong chip, flip the USB-C cable; if it won't connect, hold
# BOOT while plugging in.
#
# The build has the app's tokens compiled in: don't share the .bin files.
#
# The repo must be somewhere Docker can mount: with Colima, ~/Documents is
# off limits by default; ~/projects works.
#
# Env: IDF_IMAGE (default espressif/idf:v5.4.5, as CI).
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)

APP=${1:-kaffi}
IDF_IMAGE=${IDF_IMAGE:-espressif/idf:v5.4.5}
APP_DIR=apps/$APP
OUT=build/docker

[ -d "$APP_DIR" ] || { echo "docker-build: no app at $APP_DIR" >&2; exit 1; }
command -v docker >/dev/null || { echo "docker-build: docker not found" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "docker-build: Docker isn't running (colima start?)" >&2; exit 1; }

# ─── 1. Fonts, on the Mac ────────────────────────────────────────────────────
if [ "$(uname)" != "Darwin" ]; then
  echo "docker-build: the SF fonts can only be made on a Mac" >&2
  exit 1
fi
command -v npx >/dev/null || { echo "docker-build: npx not found (brew install node)" >&2; exit 1; }
if command -v uv >/dev/null; then
  uv run --quiet --with fonttools==4.69.1 scripts/gen_fonts.py "$APP"
else
  # No uv: a small venv of our own, made once.
  venv="${XDG_CACHE_HOME:-$HOME/.cache}/knob/fonts-venv"
  if [ ! -x "$venv/bin/python" ]; then
    python3 -m venv "$venv"
    "$venv/bin/pip" install --quiet fonttools==4.69.1
  fi
  "$venv/bin/python" scripts/gen_fonts.py "$APP"
fi

if [ "$APP" = kaffi ] && [ ! -f "$APP_DIR/sdkconfig.defaults.local" ]; then
  echo "docker-build: warning: no $APP_DIR/sdkconfig.defaults.local, so no Sanity tokens." >&2
  echo "  The firmware builds but can't reach Sanity. Copy the .template and fill it in." >&2
fi

# ─── 2 + 3. Build and merge, in Docker ───────────────────────────────────────
# From a terminal, -it lets Ctrl-C reach the build.
tty=(); [ -t 0 ] && [ -t 1 ] && tty=(-it)
if ! docker run --rm ${tty[@]+"${tty[@]}"} \
  -v "$ROOT":/project \
  -w "/project/$APP_DIR" \
  -e APP="$APP" -e OUT="$OUT" \
  "$IDF_IMAGE" \
  bash -c '
    set -e
    # A folder Docker cannot share shows up empty instead of failing.
    [ -f CMakeLists.txt ] || { echo "the repo looks empty in Docker"; exit 1; }
    . "$IDF_PATH/export.sh" >/dev/null
    idf=(idf.py -B "$OUT" -D SDKCONFIG="$OUT/sdkconfig")
    # An existing sdkconfig wins over sdkconfig.defaults*, so a defaults file
    # changed, added or removed since the last build (say, tokens filled in
    # later) would be ignored. Start afresh when they differ.
    sum=$(for f in sdkconfig.defaults*; do echo "$f"; cat "$f"; done | sha256sum)
    if [ -f "$OUT/sdkconfig" ] && [ "$sum" != "$(cat "$OUT/defaults.sha256" 2>/dev/null)" ]; then
      echo "sdkconfig.defaults* changed: regenerating sdkconfig"
      rm "$OUT/sdkconfig"
    fi
    # set-target wipes the build dir, so only on the first run.
    [ -f "$OUT/CMakeCache.txt" ] || "${idf[@]}" set-target esp32s3
    "${idf[@]}" build
    echo "$sum" > "$OUT/defaults.sha256"
    cd "$OUT"
    python -m esptool --chip esp32s3 merge_bin -o "$APP-merged.bin" @flash_args
  '; then
  echo "docker-build: the build failed. If it says the repo looks empty, Docker can't" >&2
  echo "  see $ROOT: with Colima, ~/Documents isn't shared; ~/projects is." >&2
  exit 1
fi

echo
echo "Built $APP_DIR/$OUT/$APP-merged.bin"
echo "New knob (wipes Wi-Fi, office and unsent taps), at 0x0:"
echo "  uvx esptool --chip esp32s3 write-flash 0x0 $APP_DIR/$OUT/$APP-merged.bin"
echo "  or https://espressif.github.io/esptool-js/"
echo "Update a knob, keeping its settings:"
echo "  (cd $APP_DIR/$OUT && uvx esptool --chip esp32s3 write-flash @flash_args)"
