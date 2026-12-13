#!/bin/sh
# Runs the activity monitor in a headless WayStep and captures each tab.
#
# Usage: [OUTPUTS=1024x768@2] [TABS="disks"] scripts/capture.sh
#
# OUTPUTS is WayStep's --headless list of outputs (default 1024x768);
# the window opens on the first. TABS names the tabs to capture (default
# all of them).
#
# Needs a built WayStep beside this tree (../waystep/zig-out) and a built
# activity monitor (zig build). Runs WayStep with a fresh HOME. Captures
# go to .amp/in/artifacts/am-*.png.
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
	TMP=$(mktemp -d "$ROOT/.amp/in/capture.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
	export XDG_CONFIG_DIRS=/nonexistent
	export WAYSTEP_PKGDATADIR="$WS/zig-out/share/waystep" WAYSTEP_PKGCONFDIR="$WS/zig-out/etc/waystep"
	env -u DISPLAY HOME="$TMP/home" AM_TMP="$TMP" TABS="${TABS:-}" timeout 120 "$WS/zig-out/bin/waystep" \
		--headless "${OUTPUTS:-1024x768}" --system-fontconfig --no-xwayland \
		-s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the captures finished" >&2
		exit 2
	fi
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${AM_TMP:?}
OUT=$TMP/out
: >"$OUT"
trap '"$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT

sleep 0.5
for tab in ${TABS:-applications processes performance networking disks}; do
	"$AM" --tab "$tab" >"$TMP/am-$tab.log" 2>&1 &
	PID=$!
	# Several samples, so the graphs have a history.
	sleep 4
	"$CTL" capture "$ART/am-$tab.png" >/dev/null
	if kill -0 "$PID" 2>/dev/null; then
		echo "ok   $tab runs" >>"$OUT"
	else
		echo "FAIL $tab exited early" >>"$OUT"
		cat "$TMP/am-$tab.log" >>"$OUT"
	fi
	kill "$PID" 2>/dev/null || true
	wait "$PID" 2>/dev/null || true
	sleep 0.3
done
