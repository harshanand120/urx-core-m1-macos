#!/bin/sh
# Mouse report rate per connection. Start moving the mouse fast in circles right after running; it listens for 5 s.
# Launched via `open` so macOS checks CoreM1's Input Monitoring permission, not the terminal's.
out=$(mktemp)
open -n -W --stdout "$out" "$(dirname "$0")/CoreM1.app" --args --rate
cat "$out"
rm -f "$out"
