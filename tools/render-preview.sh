#!/usr/bin/env bash
# Run on Omarchy with Quickshell, FFmpeg and the installed shell components.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
mkdir "$work/shell" "$work/frames" "$work/home"
for item in "${OMARCHY_PATH:-/usr/share/omarchy}"/shell/*; do
  [[ $(basename "$item") == shell.qml ]] || ln -s "$item" "$work/shell/"
done
ln -s "$PWD" "$work/shell/plugin"
cp tools/Preview.qml "$work/shell/shell.qml"
export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QT_QPA_PLATFORMTHEME= QT_STYLE_OVERRIDE=
export ONESOUND_FRAMES="$work/frames" HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config"
timeout 60 qs -p "$work/shell" --no-color </dev/null
test -s "$work/frames/149.png"
ffmpeg -v error -framerate 15 -i "$work/frames/%03d.png" -filter_complex \
  '[0:v]split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle' \
  -loop 0 "$work/preview.gif"
mv "$work/preview.gif" preview.gif
