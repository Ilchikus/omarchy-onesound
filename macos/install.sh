#!/bin/bash
# Build the app in the logged-in user's account. No Homebrew or root access.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
id=io.github.ilchikus.onesound
domain="gui/$(id -u)"
app="$HOME/Applications/OneSound.app"
settings="$HOME/.config/onesound/mac.env"
agent="$HOME/Library/LaunchAgents/$id.plist"
log="$HOME/Library/Logs/OneSound.log"

if [[ ${1:-} == --build-only && $# == 2 ]]; then
  stage=$2
  mkdir -p "$stage"
else
  [[ $# == 0 ]] || { echo 'Usage: install.sh [--build-only DIRECTORY]' >&2; exit 1; }
  mkdir -p "$HOME/Applications"
  stage=$(mktemp -d "$HOME/Applications/.onesound.XXXXXXXX")
fi
build="$stage/OneSound.app"
[[ ! -e "$build" ]] || { echo "Target already exists: $build" >&2; exit 1; }
mkdir -p "$build/Contents/MacOS"
cp Info.plist "$build/Contents/"
swiftc -O -module-name OneSound -o "$build/Contents/MacOS/OneSound" main.swift Group.swift Output.swift
codesign --force --sign "${ONESOUND_SIGN_IDENTITY:--}" "$build"
codesign --verify --strict "$build"
cp agent.plist.in "$stage/agent.plist"
plutil -replace ProgramArguments.0 -string "$app/Contents/MacOS/OneSound" "$stage/agent.plist"
plutil -replace StandardOutPath -string "$log" "$stage/agent.plist"
plutil -replace StandardErrorPath -string "$log" "$stage/agent.plist"
plutil -lint "$stage/agent.plist" "$build/Contents/Info.plist"
[[ $# == 0 ]] || exit 0

if [[ -e "$app" && "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" != "$id" ]]; then
  echo "Another application is installed at $app. Leaving it unchanged." >&2
  exit 1
fi
mkdir -p "$(dirname "$settings")" "$(dirname "$agent")" "$(dirname "$log")"
if [[ ! -e "$settings" ]]; then
  read -r -s -p 'Paste your OneSound group key and press Return: ' key
  echo
  [[ "$key" =~ ^[0-9a-f]{64}$ ]] || { echo "Invalid key." >&2; exit 1; }
  cat > "$settings" <<CONFIG
ID=$(openssl rand -hex 6)
KEY=$key
SYNC_VOLUME=1
SYNC_TALK=1
DISCOVER=1
PEERS=
PORT=47812
LEVEL=40
FADE_MS=250
CONFIG
  unset key
else
  echo "Keeping $settings"
fi
chmod 600 "$settings"
launchctl bootout "$domain/$id" 2>/dev/null || true
if [[ -e "$app" ]]; then mv "$app" "$stage/previous.app"; fi
mv "$build" "$app"
mv "$stage/agent.plist" "$agent"
launchctl bootstrap "$domain" "$agent"
if [[ -e "$stage/previous.app" ]]; then
  mv "$stage/previous.app" "$HOME/.Trash/OneSound-$(date +%s).app"
fi
rmdir "$stage"
echo "Allow OneSound under Privacy & Security → Local Network if prompted."
echo "Check $log for startup and permission errors."
