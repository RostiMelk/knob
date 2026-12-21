#!/usr/bin/env bash
# Builds an app in the espressif/idf Docker image, so you don't need ESP-IDF
# installed, and merges it into one file to flash from the browser.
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
# Docker on a Mac can't reach USB, so flash from the Mac itself, either
#   uvx esptool --chip esp32s3 write-flash 0x0 apps/<app>/build/docker/<app>-merged.bin
# or from Chrome at https://espressif.github.io/esptool-js/: Connect,
# address 0x0, pick the merged file, Program.
# If it finds the wrong chip, flip the USB-C cable; if it won't connect, hold
# BOOT while plugging in.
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
tty=(); [ -t 1 ] && tty=(-t)
docker run --rm ${tty[@]+"${tty[@]}"} \
  -v "$ROOT":/project \
  -w "/project/$APP_DIR" \
  -e APP="$APP" -e OUT="$OUT" \
  "$IDF_IMAGE" \
  bash -c '
    set -e
    . "$IDF_PATH/export.sh" >/dev/null
    idf=(idf.py -B "$OUT" -D SDKCONFIG="$OUT/sdkconfig")
    # An existing sdkconfig wins over sdkconfig.defaults*, so a changed
    # default (say, tokens filled in later) would be ignored. Start afresh.
    for f in sdkconfig.defaults*; do
      if [ "$f" -nt "$OUT/sdkconfig" ]; then
        echo "$f changed: regenerating sdkconfig"
        rm -f "$OUT/sdkconfig"
        break
      fi
    done
    # set-target wipes the build dir, so only on the first run.
    [ -f "$OUT/CMakeCache.txt" ] || "${idf[@]}" set-target esp32s3
    "${idf[@]}" build
    cd "$OUT"
    python -m esptool --chip esp32s3 merge_bin -o "$APP-merged.bin" @flash_args
  '

if [ ! -s "$APP_DIR/$OUT/$APP-merged.bin" ]; then
  echo "docker-build: no merged image came back (is $ROOT shared with Docker?)" >&2
  exit 1
fi
echo
echo "Ready to flash: $ROOT/$APP_DIR/$OUT/$APP-merged.bin  (address 0x0)"
echo "  https://espressif.github.io/esptool-js/"
