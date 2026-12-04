#!/bin/bash
# End-to-end test in a real Rex pane. It moves the mouse and clicks: don't touch the
# mouse while it runs (about a minute). Run it from a Rex pane: ./scripts/test.sh
set -u
cd "$(dirname "$0")/.."
LOG=~/Library/Logs/terminal-app.log
BIN="$PWD/.build/release/terminal-app"
KIT=.build/testkit
DOC=.build/test-doc.txt
pass=0; fail=0
ok()   { echo "  ok    $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL  $1"; fail=$((fail + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

[ -n "${REX_BLOCK:-}" ] || { echo "run this in a Rex pane"; exit 2; }
swift build -c release 2>&1 | tail -1
swiftc -O -o "$KIT" scripts/testkit.swift || exit 2
printf 'ALPHA BRAVO CHARLIE DELTA\n' > "$DOC"; for i in $(seq 1 300); do echo "line $i of a long document" >> "$DOC"; done

PANE=$(rex split -b "$REX_BLOCK" --focus=false)
sleep 2   # let its shell start
trap 'rex send-key -b "$PANE" ctrl+q >/dev/null 2>&1; sleep 1; rex block close "$PANE" >/dev/null 2>&1' EXIT
sleep 1

lines() { wc -l < "$LOG"; }
since() { tail -n +$(($1 + 1)) "$LOG"; }
# start APP-ARGS: run terminal-app in the test pane and wait for the first frame
start() {
  rex send-key -b "$PANE" ctrl+q >/dev/null 2>&1; sleep 1.2
  rex send-key -b "$PANE" ctrl+c >/dev/null 2>&1; sleep 0.3   # in some shells ctrl+q starts a search
  N=$(lines)
  rex send -b "$PANE" "env TERMINAL_APP_DEBUG=1 $BIN $*" && rex send-key -b "$PANE" enter
  for _ in $(seq 1 60); do sleep 0.2; since "$N" | grep -q -E 'first frame|fatal' && break; done
  since "$N" | grep -q 'first frame'
}
# calibrate: hover over the pane so it learns where it is; sets PX PY (pane top-left on
# screen) and WX WY (the window's offset inside the pane)
calibrate() {
  local n; n=$(lines)
  open -a Rex; sleep 0.4   # Rex reports the mouse only while it's the active app
  read -r RX RY RW RH < <("$KIT" rex)
  # sweep across Rex's window until the pane has seen the cursor (twice, at rest)
  for x in $(seq $((RX + RW - 30)) -40 $((RX + 30))); do
    "$KIT" move "$x" $((RY + RH / 2)); sleep 0.12; "$KIT" move $((x + 3)) $((RY + RH / 2)); sleep 0.12
    since "$n" | grep -q calibrated && break; done
  local off geo
  since "$n" | grep -q calibrated || echo "        (no new calibration: using the last one)"
  off=$(grep calibrated "$LOG" | tail -1 | sed -E 's/.*offset \(([-0-9.]+), ([-0-9.]+)\).*/\1 \2/')
  geo=$(grep geometry "$LOG" | tail -1 | sed -E 's/.*window=([-0-9]+),([-0-9]+) content=([-0-9]+),([-0-9]+).*/\1 \2 \3 \4/')
  read -r OX OY <<< "$off"; read -r GX GY CX CY <<< "$geo"
  PX=$((RX + ${OX%.*})); PY=$((RY + ${OY%.*})); WX=$((GX - CX)); WY=$((GY - CY))
  [ -n "${VERBOSE:-}" ] && echo "        pane at $PX,$PY, window at +$WX,+$WY in it"
}
# at X Y: screen point of window point X Y
at() { echo $((PX + WX + $1)) $((PY + WY + $2)); }

echo "Calculator"
osascript -e 'quit app "Calculator"' >/dev/null 2>&1; sleep 0.5
N=$(lines)
start open Calculator && ok "starts" || bad "starts"
since "$N" | grep -o 't+[0-9]*ms first frame' | sed 's/^/        /'
calibrate
for k in "88 155" "33 210" "198 320" "88 320" "198 375"; do "$KIT" click $(at $k); sleep 0.25; done   # C 7 + 2 =
check "7 + 2 = 9" "$("$KIT" calc | grep -o '9$')" "9"
since "$N" | grep -o 'press -> next frame [0-9]*ms' | sed 's/^/        /' | head -5

echo "Zoom the pane (new display), click, unzoom"
N=$(lines)
rex zoom -b "$PANE" --on; for _ in $(seq 1 40); do sleep 0.2; since "$N" | grep -q 'display swapped' && break; done; sleep 0.5
since "$N" | grep -q 'display swapped' && ok "grows" || bad "grows"
calibrate; "$KIT" click $(at 88 155); sleep 0.25; "$KIT" click $(at 33 210); sleep 0.3
check "click after zoom" "$("$KIT" calc | grep -o '7$')" "7"
rex zoom -b "$PANE" --off; sleep 1.5
calibrate; "$KIT" click $(at 88 155); sleep 0.25; "$KIT" click $(at 88 320); sleep 0.3
check "click after unzoom" "$("$KIT" calc | grep -o '2$')" "2"
osascript -e 'quit app "Calculator"' >/dev/null 2>&1

echo "TextEdit: select, title bar, scroll"
open -g -a TextEdit "$DOC"; sleep 1
start open --window test-doc.txt TextEdit && ok "starts" || bad "starts"
calibrate
"$KIT" drag $(at 8 37) 80; sleep 0.3
check "drag selects" "$("$KIT" selected test-doc.txt | cut -c 1-5)" "ALPHA"
read -r X0 Y0 <<< "$(grep geometry "$LOG" | tail -1 | sed -E 's/.*window=([-0-9]+),([-0-9]+).*/\1 \2/')"
"$KIT" drag $(at 300 12) 120; sleep 0.8
read -r X1 Y1 <<< "$(grep geometry "$LOG" | tail -1 | sed -E 's/.*window=([-0-9]+),([-0-9]+).*/\1 \2/')"
check "title bar doesn't move it" "$X1,$Y1" "$X0,$Y0"
"$KIT" scroll $(at 300 300) -40 40; sleep 0.5
[ "$("$KIT" visible test-doc.txt)" -gt 0 ] && ok "scrolls" || bad "scrolls"
rex send-key -b "$PANE" ctrl+q; sleep 1
osascript -e 'tell application "TextEdit" to close (every document whose name is "test-doc.txt") saving no' >/dev/null 2>&1

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
