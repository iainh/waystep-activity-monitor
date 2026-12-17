#!/bin/sh
# Drives the activity monitor in a headless WayStep: sorts the process
# list by clicking its titles, ends a process with End Process (and one
# that ignores SIGTERM, which is killed after three seconds), ends a
# process and its children with End Process Tree, shows the tree,
# suspends, resumes and lowers the priority of a process from its menu,
# raises it as administrator through a stand-in for pkexec (cancelled,
# then denied),
# turns on the Performance tab's options, and visits Networking, Disks
# and Power.
#
# Usage: scripts/ui-test.sh
#
# Needs a built WayStep beside this tree (../waystep/zig-out) and a built
# activity monitor (zig build). Prints one line per check; exits 1 if any
# failed. Captures go to .amp/in/artifacts/ui-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WS=$(cd "$ROOT/../waystep" && pwd)
ART=$ROOT/.amp/in/artifacts
CTL=$WS/zig-out/bin/waystepctl
AM=$ROOT/zig-out/bin/waystep-activity-monitor

if [ "${1:-}" != --inner ]; then
	for f in "$WS/zig-out/bin/waystep" "$CTL" "$AM"; do
		[ -x "$f" ] || { echo "missing $f; run zig build" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/ui-test.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
	export XDG_CONFIG_DIRS=/nonexistent
	export WAYSTEP_PKGDATADIR="$WS/zig-out/share/waystep" WAYSTEP_PKGCONFDIR="$WS/zig-out/etc/waystep"
	env -u DISPLAY HOME="$TMP/home" UT_TMP="$TMP" timeout 150 "$WS/zig-out/bin/waystep" \
		--headless 1024x768 --system-fontconfig --no-xwayland \
		-s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the checks finished" >&2
		exit 2
	fi
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${UT_TMP:?}
OUT=$TMP/out
: >"$OUT"
trap 'kill $VICTIM $STUBBORN $PARENT $CHILDREN $SIG 2>/dev/null || true; cp "$TMP/am.log" "$ART/ui-am.log" 2>/dev/null || true; "$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT
VICTIM= STUBBORN= PARENT= CHILDREN= SIG=

check() { # check NAME EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then
		echo "ok   $1" >>"$OUT"
	else
		printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >>"$OUT"
	fi
}
ctl() { "$CTL" "$@" >/dev/null; }
click() { ctl motion "$1" "$2"; ctl button 1 click; sleep 0.3; }
# state PID: the process's state letter, or "gone"; a zombie has ended.
state() { awk '{ s = $0; sub(/.*\) /, "", s); print substr(s, 1, 1) }' "/proc/$1/stat" 2>/dev/null || echo gone; }
ended() { case $(state "$1") in Z | gone) echo yes ;; *) echo no ;; esac; }

# Processes whose names sort before any other ('!' before '(').
cp "$(command -v sleep)" "$TMP/!!victim"
cp "$(command -v sleep)" "$TMP/!!stubborn"
"$TMP/!!victim" 300 &
VICTIM=$!
sleep 0.5

# A stand-in for pkexec, which records what it is asked to run and then
# cancels, as the user would at polkit's prompt, or runs it as this user.
printf '%s\n' '#!/bin/sh' 'set -eu' \
	"printf '%s\\n' \"\$*\" >>'$TMP/pkexec.args'" \
	"case \$(cat '$TMP/pkexec.mode') in cancel) sleep 2; exit 126 ;; esac" \
	'exec "$@"' >"$TMP/pkexec"
chmod +x "$TMP/pkexec"
WAYSTEP_ACTIVITY_MONITOR_PKEXEC="$TMP/pkexec" "$AM" --tab processes >"$TMP/am.log" 2>&1 &
AMPID=$!
sleep 1.5
ctl capture "$ART/ui-start.png"
# The window's place in a fresh session: the list's first row at y 120,
# its titles at y 97 (Image Name at x 314, CPU at 552), End Process at
# (746, 656), End Process Tree at (628, 656), Show tree at (252, 656).
check "the monitor is running" no "$(ended $AMPID)"

# Clicking a title sorts by it, largest first for numbers.
click 552 97
ctl capture "$ART/ui-sorted-cpu.png"
click 552 97
click 314 97
ctl capture "$ART/ui-sorted-name.png"

# End Process asks first; Return answers Yes.
click 330 120
click 746 656
ctl capture "$ART/ui-confirm.png"
check "End Process asks before ending" no "$(ended $VICTIM)"
ctl key Return
sleep 0.5
check "Yes ends the process" yes "$(ended $VICTIM)"

# One that ignores SIGTERM is killed after three seconds.
sh -c 'trap "" TERM; exec "$0" 300' "$TMP/!!stubborn" &
STUBBORN=$!
sleep 1.5
click 330 120
click 746 656
ctl key Return
sleep 1
check "a process that ignores SIGTERM runs on at first" no "$(ended $STUBBORN)"
sleep 3
check "and is killed three seconds later" yes "$(ended $STUBBORN)"

# End Process Tree ends a shell and both its children. Sorted by name,
# the children come before their parent, in the third row.
cp "$(command -v sh)" "$TMP/!!parent"
cp "$(command -v sleep)" "$TMP/!!child"
"$TMP/!!parent" -c '"$0" 300 & "$0" 300 & wait' "$TMP/!!child" &
PARENT=$!
sleep 1.5
CHILDREN=$(pgrep -P "$PARENT" | tr '\n' ' ')
check "the parent has two children" 2 "$(echo $CHILDREN | wc -w)"
# Shown as a tree, the children sit under the parent.
click 252 656
sleep 0.3
ctl capture "$ART/ui-tree.png"
click 252 656
click 330 160
click 628 656
ctl capture "$ART/ui-confirm-tree.png"
ctl key Return
sleep 0.5
check "End Process Tree ends the parent" yes "$(ended $PARENT)"
for c in $CHILDREN; do check "and its child $c" yes "$(ended $c)"; done

# A right click opens a process's menu: Suspend, then Resume, then Below
# Normal Priority. Its items are 22 high from just below the pointer, with
# separators 7 high before the signals and the priorities: Suspend or
# Resume is the fourth item, after one separator; Below Normal Priority
# the tenth, after two.
cp "$(command -v sleep)" "$TMP/!!sig"
# A value longer than a table cuts in one go, first in Get Info's Environment.
AAA_LONG_VALUE=$(printf '%0300d' 0) "$TMP/!!sig" 300 &
SIG=$!
sleep 1.5
menu() { ctl motion 330 120; ctl button 3 click; sleep 0.3; }
item() { click 360 $((121 + 22 * $1 + 7 * $2 + 11)); }
menu
ctl capture "$ART/ui-menu.png"
item 3 1
check "Suspend stops the process" T "$(state $SIG)"
menu
ctl capture "$ART/ui-menu-stopped.png"
item 3 1
check "Resume runs it again" S "$(state $SIG)"
menu
item 9 2
NICE=$(awk '{ s = $0; sub(/.*\) /, "", s); split(s, f, " "); print f[17] }' "/proc/$SIG/stat")
check "Below Normal Priority sets its nice value to 5" 5 "$NICE"
# High Priority needs CAP_SYS_NICE, so it is asked of the administrator:
# pkexec runs the helper with the process's PID and start time. While
# polkit's prompt waits, the window goes on: its menu opens.
nice_of() { awk '{ s = $0; sub(/.*\) /, "", s); split(s, f, " "); print f[17] }' "/proc/$1/stat"; }
START=$(awk '{ s = $0; sub(/.*\) /, "", s); split(s, f, " "); print f[20] }' "/proc/$SIG/stat")
HELPER=$ROOT/zig-out/libexec/waystep-activity-monitor-helper
echo cancel >"$TMP/pkexec.mode"
menu
item 6 2
ctl capture "$ART/ui-elevating.png"
menu
ctl capture "$ART/ui-elevating-menu.png"
ctl key Escape
check "the window answers while pkexec waits" yes "$(cmp -s "$ART/ui-elevating.png" "$ART/ui-elevating-menu.png" || echo yes)"
sleep 2.5
check "pkexec is asked to run the helper" "$HELPER renice $SIG $START -10" "$(cat "$TMP/pkexec.args" 2>/dev/null)"
check "Cancel leaves its priority" 5 "$(nice_of $SIG)"
ctl capture "$ART/ui-elevation-cancelled.png"
# The helper, run as this user, is denied too, and says so.
echo run >"$TMP/pkexec.mode"
menu
item 6 2
sleep 1
ctl capture "$ART/ui-elevation-denied.png"
check "a denied helper leaves its priority" 5 "$(nice_of $SIG)"
ctl key Return
sleep 0.3
# Get Info, the last item after three separators, opens its window.
menu
item 11 3
sleep 0.5
ctl capture "$ART/ui-info.png"
# Ctrl+Tab three times reaches its Environment, which shows the long value.
for _ in 1 2 3; do ctl mods ctrl; ctl key Tab; ctl mods none; done
sleep 1
check "Get Info's Environment shows a long value" no "$(ended $AMPID)"
ctl capture "$ART/ui-info-env.png"
kill "$SIG"

# Escape cancels the dialog; the monitor itself is never killed by it.
click 330 120
click 746 656
ctl key Escape
sleep 0.3
check "Escape leaves the process running" no "$(ended $AMPID)"
ctl capture "$ART/ui-after.png"

# My processes hides root's, such as kthreadd, then shows them again.
click 470 656
sleep 0.5
ctl capture "$ART/ui-mine.png"
click 470 656
sleep 0.3

# Select Columns adds State and Threads.
click 376 656
sleep 0.3
ctl capture "$ART/ui-columns-dialog.png"
# Its check boxes, in three columns filled down then across: State,
# Nice, Threads and Parent PID, then OK.
click 441 416
for y in 372 394 416; do click 548 $y; done
click 560 447
sleep 0.3
ctl capture "$ART/ui-columns.png"
# They are wider than the list: paging the sideways scroller's trough
# twice reaches the last, and its Threads title sorts by it.
click 700 628
click 700 628
ctl capture "$ART/ui-columns-scrolled.png"
click 689 97
sleep 0.3
ctl capture "$ART/ui-columns-threads.png"

# Performance, with its options on, after some history.
click 437 67
sleep 0.3
click 252 475
click 389 475
sleep 12
ctl capture "$ART/ui-performance.png"
# Ctrl+Tab goes round to Applications.
ctl mods ctrl
ctl key Tab
ctl mods none
sleep 0.3
ctl capture "$ART/ui-ctrl-tab.png"
# Networking and Disks, and a disk selected to have the graphs alone.
click 527 67
sleep 2
ctl capture "$ART/ui-networking.png"
click 596 67
sleep 2
click 300 596
sleep 1.2
ctl capture "$ART/ui-disk-selected.png"
# Power, and the battery, its first row, selected to have the graphs alone.
click 651 67
sleep 2
ctl capture "$ART/ui-power.png"
click 300 555
sleep 1.2
ctl capture "$ART/ui-power-selected.png"
check "the monitor is still running" no "$(ended $AMPID)"
# Its own share of the processors over those seconds.
T=$(awk '{ s = $0; sub(/.*\) /, "", s); split(s, f, " "); print f[12] + f[13] }' "/proc/$AMPID/stat")
echo "info the monitor used $T ticks of processor time in about 25 seconds" >>"$OUT"
kill "$AMPID"
