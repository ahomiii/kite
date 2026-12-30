#!/bin/bash
# Answers macOS's "Do you want to change your default web browser?" with "Keep" (the current
# default stays) whenever a browser under test asks, and logs who asked.
#   ./keep-default.sh <log file>     runs until killed
LOG="$1"
while true; do
  if [ "$(osascript -e 'tell application "System Events" to tell process "CoreServicesUIAgent" to count windows' 2>/dev/null)" -gt 0 ] 2>/dev/null; then
    asked=$(osascript -e 'tell application "System Events" to tell process "CoreServicesUIAgent" to get name of every button of window 1' 2>/dev/null)
    osascript -e 'tell application "System Events" to tell process "CoreServicesUIAgent" to click (first button of window 1 whose name starts with "Keep")' >/dev/null 2>&1 \
      && echo "$(date +%FT%T) kept the default ($asked)" >> "$LOG"
  fi
  sleep 3
done
