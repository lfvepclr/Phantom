#!/usr/bin/env bash
# Phantom HarmonyOS on-device benchmark: measure one scenario and judge it.
#
# What it does while you drive the phone:
#   1. samples `ifconfig vpn-tun` once a second (bytes + TX/RX dropped)
#   2. snapshots the client's stats JSON and VPN-extension CPU/RSS before/after
#   3. captures the negotiated cipher and hardware-AES capability
#   4. pulls the TUN trace and runs scripts/tun-trace-report.py on it
#   5. prints one summary block (optionally appended to a report file)
#
# Usage:
#   scripts/harmony-bench.sh --label "video 1080p" --seconds 60 \
#     --transport tcp --mode smart
#   scripts/harmony-bench.sh --label "dl.google.com" --seconds 60 \
#     --transport quic --mode proxy --out tests/PERF_TUN_PATH_REPORT.md
#
# Run it, then do the scenario on the phone (play the video / start the
# download). Restart the tunnel right before each measurement: the trace file is
# truncated on every start, so the numbers are per-scenario.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="/data/app/el2/100/base/co.phantom.harmony/haps/entry/files"
HDC="${HDC:-/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc}"
LABEL="scenario"
SECONDS_TO_RUN=60
TRANSPORT="tcp"
TRAFFIC_MODE="smart"
OUT=""
WORK="$(mktemp -d "${TMPDIR:-/tmp}/phantom-bench.XXXXXX")"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --label) LABEL="${2:?}"; shift 2 ;;
        --seconds) SECONDS_TO_RUN="${2:?}"; shift 2 ;;
        --transport) TRANSPORT="${2:?}"; shift 2 ;;
        --mode) TRAFFIC_MODE="${2:?}"; shift 2 ;;
        --out) OUT="${2:?}"; shift 2 ;;
        --hdc) HDC="${2:?}"; shift 2 ;;
        -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
        *) echo "unknown flag: $1" >&2; exit 2 ;;
    esac
done

case "$TRANSPORT" in tcp|quic) ;; *)
    echo "ERROR: --transport must be tcp or quic" >&2
    exit 2
esac
case "$TRAFFIC_MODE" in direct|smart|proxy) ;; *)
    echo "ERROR: --mode must be direct, smart or proxy" >&2
    exit 2
esac

[[ -x "$HDC" ]] || { echo "ERROR: hdc not found at $HDC (set HDC=…)" >&2; exit 1; }

shell() { "$HDC" shell "$1" 2>/dev/null; }

if ! python3 - "$HDC" <<'PY'
import subprocess
import sys

try:
    result = subprocess.run(
        [sys.argv[1], "list targets"],
        capture_output=True,
        text=True,
        timeout=8,
    )
except subprocess.TimeoutExpired:
    sys.exit(1)

targets = [line for line in result.stdout.splitlines() if line.strip()]
sys.exit(0 if result.returncode == 0 and targets else 1)
PY
then
    echo "ERROR: no device connected (hdc list targets is empty or HDC is unavailable)" >&2
    exit 1
fi

# --- helpers -------------------------------------------------------------

# `ifconfig vpn-tun` → "rx_bytes tx_bytes rx_dropped tx_dropped".
#
# Note the counter is part of the token (`bytes:25994594`), not a separate
# field — matching on `$i == "bytes:"` silently yields 0 for every sample.
read_tun_counters() {
    shell "ifconfig vpn-tun" | awk '
        /RX packets/ { for (i = 1; i <= NF; i++) if ($i ~ /^dropped:/) rx_drop = substr($i, 9) }
        /TX packets/ { for (i = 1; i <= NF; i++) if ($i ~ /^dropped:/) tx_drop = substr($i, 9) }
        # `RX bytes:<n> TX bytes:<m>` is a single line, so each counter has to be
        # taken from the field *after* its own label — matching the first
        # `bytes:` token twice reports the download figure as the upload too.
        /RX bytes/   { for (i = 1; i <= NF; i++) if ($i == "RX") { rx = substr($(i+1), 7); break } }
        /TX bytes/   { for (i = 1; i <= NF; i++) if ($i == "TX") { tx = substr($(i+1), 7); break } }
        END { printf "%d %d %d %d\n", rx, tx, rx_drop, tx_drop }'
}

read_stats() {
    shell "cat $SANDBOX/phantom_vpn_stats.txt" | tr -d '\r' | grep -m1 '{' || true
}

read_stats_counter() {
    python3 -c '
import json, sys
try:
    print(int(json.loads(sys.argv[1]).get(sys.argv[2], 0)))
except Exception:
    print(0)
' "$1" "$2"
}

# The extension process owns the TUN and the Rust relay. Prefer an explicit
# VPN-extension marker, then fall back to the app bundle so vendor-specific
# process naming does not silently disable this measurement.
read_extension_pid() {
    local pid
    pid="$(shell 'for p in /proc/[0-9]*; do
        test -r "$p/cmdline" || continue
        c=$(tr "\000" " " < "$p/cmdline" 2>/dev/null)
        case "$c" in
            *PhantomVpnExtension*|*co.phantom.harmony*vpn*) echo "${p##*/}"; exit 0 ;;
        esac
    done' | tr -d '\r' | head -n1)"
    if [[ -z "$pid" ]]; then
        pid="$(shell 'for p in /proc/[0-9]*; do
            test -r "$p/cmdline" || continue
            c=$(tr "\000" " " < "$p/cmdline" 2>/dev/null)
            case "$c" in *co.phantom.harmony*) echo "${p##*/}"; exit 0 ;; esac
        done' | tr -d '\r' | head -n1)"
    fi
    echo "${pid:-0}"
}

read_process_cpu_ticks() {
    local pid="$1" stat
    [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 0 ]] || { echo 0; return; }
    stat="$(shell "cat /proc/$pid/stat" | tr -d '\r')"
    python3 -c '
import sys
s = sys.argv[1]
end = s.rfind(")")
if end < 0:
    print(0)
else:
    try:
        fields = s[end + 2:].split()
        print(int(fields[11]) + int(fields[12]))
    except (IndexError, ValueError):
        print(0)
' "$stat"
}

read_process_rss_kb() {
    local pid="$1"
    [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 0 ]] || { echo 0; return; }
    shell "cat /proc/$pid/status" | tr -d '\r' \
        | awk '/^VmRSS:/ { print $2; found=1; exit } END { if (!found) print 0 }'
}

read_cipher_log() {
    shell "grep -E 'cipher auto =|hardware AES:' $SANDBOX/phantom_vpn.log" 2>/dev/null \
        | tr -d '\r' | tail -n1
}

# Uid that owns the client's sandbox: the tunnel sockets in /proc/net/tcp are
# attributed to it, and so are the kernel's per-socket retransmit counters.
APP_UID="$(shell "ls -l $SANDBOX/phantom_vpn_stats.txt" | awk '{print $3}' | tr -d '\r')"
[[ -n "$APP_UID" ]] || APP_UID=0

# The outer tunnel's retransmissions, summed over the client's own sockets.
#
# This is the half of the picture the userspace counters cannot see: our TUN
# stack may be perfectly disciplined while the kernel's TCP to the server is
# re-sending every other segment because the radio link is bad.
read_kernel_retrans() {
    local total=0 per_file value
    for path in /proc/net/tcp /proc/net/tcp6; do
        value="$(shell "cat $path" | tr -d '\r' \
            | awk -v uid="$APP_UID" 'NR > 1 && $8 == uid { sum += $7 } END { print sum + 0 }')"
        total=$(( total + ${value:-0} ))
    done
    echo "$total"
}

# Radio byte counters (only while the interface exists and is up).
read_radio_counters() {
    local iface rx=0 tx=0
    for iface in rmnet0 wlan0; do
        read -r r t <<< "$(shell "ifconfig $iface" | tr -d '\r' | awk '
            /RX bytes/ { for (i = 1; i <= NF; i++) if ($i == "RX") { r = substr($(i+1), 7); break } }
            /TX bytes/ { for (i = 1; i <= NF; i++) if ($i == "TX") { t = substr($(i+1), 7); break } }
            END { printf "%d %d\n", r, t }')"
        if [[ "$iface" == "rmnet0" ]]; then rx=$((rx + ${r:-0})); tx=$((tx + ${t:-0}));
        else rx=$((rx + ${r:-0})); tx=$((tx + ${t:-0})); fi
    done
    echo "$rx $tx"
}

echo "▶ Phantom HarmonyOS bench — $LABEL (${SECONDS_TO_RUN}s)"
echo "  scenario class: ${TRANSPORT^^}/${TRAFFIC_MODE^^}"
echo "  trace is truncated on every tunnel restart; restart it now if you have not."

EXT_PID="$(read_extension_pid)"
CLK_TCK="$(shell "getconf CLK_TCK" 2>/dev/null | tr -dc '0-9' | head -c8)"
[[ -n "$CLK_TCK" && "$CLK_TCK" -gt 0 ]] || CLK_TCK=100
BEFORE_TUN="$(read_tun_counters)"
BEFORE_STATS="$(read_stats)"
BEFORE_RETRANS="$(read_kernel_retrans)"
BEFORE_CPU_TICKS="$(read_process_cpu_ticks "$EXT_PID")"
BEFORE_RSS_KB="$(read_process_rss_kb "$EXT_PID")"
CIPHER_LOG="$(read_cipher_log)"
echo "$BEFORE_STATS" > "$WORK/stats.jsonl"

echo "  sampling vpn-tun once a second … (drive the phone now)"
SAMPLES="$WORK/tun.csv"
echo "second,rx_bytes,tx_bytes,rx_dropped,tx_dropped,kernel_retrans" > "$SAMPLES"
for ((i = 1; i <= SECONDS_TO_RUN; i++)); do
    read -r rx tx rx_drop tx_drop <<< "$(read_tun_counters)"
    echo "$i,$rx,$tx,$rx_drop,$tx_drop,$(read_kernel_retrans)" >> "$SAMPLES"
    sleep 1
done

AFTER_TUN="$(read_tun_counters)"
AFTER_STATS="$(read_stats)"
AFTER_RETRANS="$(read_kernel_retrans)"
AFTER_CPU_TICKS="$(read_process_cpu_ticks "$EXT_PID")"
AFTER_RSS_KB="$(read_process_rss_kb "$EXT_PID")"
echo "$AFTER_STATS" >> "$WORK/stats.jsonl"

# --- pull the trace and analyse -----------------------------------------

echo "  pulling phantom_tun_trace.log …"
"$HDC" file recv "$SANDBOX/phantom_tun_trace.log" "$WORK/phantom_tun_trace.log" >/dev/null 2>&1 || true

set +e
python3 "$REPO_ROOT/scripts/tun-trace-report.py" \
    "$WORK/phantom_tun_trace.log" --stats "$WORK/stats.jsonl" --json > "$WORK/report.json"
ANALYZER_STATUS=$?
set -e

read -r b_rx b_tx b_rx_drop b_tx_drop <<< "$BEFORE_TUN"
read -r a_rx a_tx a_rx_drop a_tx_drop <<< "$AFTER_TUN"
DOWN_BYTES=$(( (a_rx - b_rx) ))
UP_BYTES=$(( (a_tx - b_tx) ))
RX_DROP_DELTA=$(( (a_rx_drop - b_rx_drop) ))
TX_DROP_DELTA=$(( (a_tx_drop - b_tx_drop) ))
DOWN_RATE=$(( DOWN_BYTES / SECONDS_TO_RUN ))
UP_RATE=$(( UP_BYTES / SECONDS_TO_RUN ))

RETRANS_DELTA=$(( AFTER_RETRANS - BEFORE_RETRANS ))
RETRANS_PER_MIN="$(python3 -c "print(round($RETRANS_DELTA * 60 / $SECONDS_TO_RUN, 2))")"
RETRANS_PER_MB="$(python3 -c "print(round($RETRANS_DELTA / ($DOWN_BYTES / 1e6), 2) if $DOWN_BYTES > 0 else 0)")"
CPU_TICKS_DELTA=$(( AFTER_CPU_TICKS - BEFORE_CPU_TICKS ))
CPU_PERCENT="$(python3 -c "print(round($CPU_TICKS_DELTA / ($SECONDS_TO_RUN * $CLK_TCK) * 100, 2))")"
RSS_DELTA_KB=$(( AFTER_RSS_KB - BEFORE_RSS_KB ))
DIRECT_DELTA=$(( $(read_stats_counter "$AFTER_STATS" route_direct) - $(read_stats_counter "$BEFORE_STATS" route_direct) ))
PROXY_DELTA=$(( $(read_stats_counter "$AFTER_STATS" route_proxy) - $(read_stats_counter "$BEFORE_STATS" route_proxy) ))

# Median of the per-second deltas is a better estimate than the mean when the
# first second includes connection setup.
MEDIAN_DOWN="$(python3 - "$SAMPLES" <<'PY'
import statistics, sys
rows = [line.strip().split(",") for line in open(sys.argv[1]).read().splitlines()[1:] if line.strip()]
values = []
for previous, current in zip(rows, rows[1:]):
    values.append(int(current[1]) - int(previous[1]))
print(int(statistics.median(values)) if values else 0)
PY
)"

VERDICT="$(python3 -c 'import json,sys; print("PASS" if json.load(open(sys.argv[1]))["pass"] else "FAIL")' "$WORK/report.json" 2>/dev/null || echo UNKNOWN)"
RETX_RATE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["checks"]["retransmits_per_minute"]["value"])' "$WORK/report.json" 2>/dev/null || echo 0)"
DUP_MB="$(python3 -c 'import json,sys; print(round(json.load(open(sys.argv[1]))["duplicate_bytes"]/1e6,2))' "$WORK/report.json" 2>/dev/null || echo 0)"
UNIQUE_MB="$(python3 -c 'import json,sys; print(round(json.load(open(sys.argv[1]))["unique_down_bytes"]/1e6,2))' "$WORK/report.json" 2>/dev/null || echo 0)"

echo ""
echo "──────── $LABEL ────────"
printf '  scenario     : %s/%s\n' "${TRANSPORT^^}" "${TRAFFIC_MODE^^}"
printf '  vpn-tun down : %s bytes (%.1f KB/s avg, %.1f KB/s median)\n' \
    "$DOWN_BYTES" "$(echo "$DOWN_RATE" | awk '{print $1/1024}')" "$(echo "$MEDIAN_DOWN" | awk '{print $1/1024}')"
printf '  vpn-tun up   : %s bytes (%.1f KB/s avg)\n' "$UP_BYTES" "$(echo "$UP_RATE" | awk '{print $1/1024}')"
printf '  RX/TX dropped: +%s / +%s\n' "$RX_DROP_DELTA" "$TX_DROP_DELTA"
printf '  routes       : proxy +%s / direct +%s\n' "$PROXY_DELTA" "$DIRECT_DELTA"
printf '  extension    : pid %s, cpu +%s ticks (%s%%), rss delta %+d KB, now %s KB\n' \
    "$EXT_PID" "$CPU_TICKS_DELTA" "$CPU_PERCENT" "$RSS_DELTA_KB" "$AFTER_RSS_KB"
printf '  cipher       : %s\n' "${CIPHER_LOG:-unavailable (log has no cipher line)}"
printf '  trace        : %s retransmits/min, %s MB duplicate vs %s MB unique\n' "$RETX_RATE" "$DUP_MB" "$UNIQUE_MB"
printf '  outer retrans: +%s kernel retransmits (%s/min, %s per MB down)\n' \
    "$RETRANS_DELTA" "$RETRANS_PER_MIN" "$RETRANS_PER_MB"
printf '  verdict      : %s\n' "$VERDICT"
echo "  artifacts    : $WORK (report.json, tun.csv, phantom_tun_trace.log)"

if [[ -n "$OUT" ]]; then
    {
        echo ""
        echo "| $(date '+%Y-%m-%d %H:%M') | $LABEL | ${TRANSPORT^^}/${TRAFFIC_MODE^^} | ${DOWN_RATE} | ${MEDIAN_DOWN} | +${TX_DROP_DELTA} | ${RETX_RATE} | ${DUP_MB} MB / ${UNIQUE_MB} MB | proxy +${PROXY_DELTA} / direct +${DIRECT_DELTA} | ${CPU_PERCENT}% / ${RSS_DELTA_KB} KB | ${VERDICT} |"
        echo "  cipher: ${CIPHER_LOG:-unavailable}"
    } >> "$OUT"
    echo "  appended a row to $OUT"
fi

exit $ANALYZER_STATUS
