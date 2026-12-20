#!/bin/bash
# mirror.sh — Mac screen into DJI Goggles 3 lenses (VOP0 plane 4).
#
#   ./mirror.sh up [fps] [Mbps]   one command: unlock check, port forward,
#                                 receiver, alpha keeper (background) and sender.
#                                 fps 100 = locked to the panel; lower = pace
#                                 the stream at that rate
#   ./mirror.sh status            what is running + the last sender line
#   ./mirror.sh stop              stop sender, receiver and the alpha keeper
#   ./mirror.sh video             bring the image back after a goggles button
#                                 press (starts whatever is not running)
#   ./mirror.sh fps N [Mbps]      restart only the sender at another rate
#   ./mirror.sh hold              foreground alpha keeper (debugging only)
#
# The goggles repaint their UI planes opaque every time you press a button,
# which hides the video plane.  `up` starts a small background loop that clears
# the alpha again every two seconds, so no second terminal is needed.
#
# Running the sender with no arguments runs it indefinitely (duration 0).
#
# The goggles' video panel (VOP 0) runs at exactly 100.079187 Hz -- see
# /proc/display/timing on the device.  Sending frames at any other rate beats
# against it: 100.000 fps slips one frame every 12.6 s (the periodic hitch),
# and an unpaced 80-120 fps stream makes the display drop and repeat frames
# every second.  The sender has a deadline pacer locked to this number.
#
# MIRROR_WINDOW=Uncrashed captures only the game window instead of the whole
# display; on a 16:9 window that is a 1:1 pixel path into the panel (no
# pillarbox, no double resample) and looks noticeably sharper.
#
# Environment knobs (all optional):
#   MIRROR_LOGDIR    where maccap.log and alpha.pid live (default $TMPDIR/g3mirror)
#   MIRROR_KEYFRAME  keyframe period in seconds (default 30)
#   MIRROR_MBPS      default bitrate when [Mbps] is omitted (default 30)
#   MIRROR_WINDOW    capture only this window (e.g. Uncrashed) instead of the display
#   MIRROR_CODEC     avc (default, H.264) or hevc (H.265).  The hevc path needs
#                    the g3live build with the VC8000D HEVC component; mirror.sh
#                    restarts the receiver when the running codec differs:
#                      MIRROR_CODEC=hevc ./mirror.sh up
# GogglesStream.app sets these itself; the CLI keeps working the same way.
#
# Stop:  ./mirror.sh stop   (or ./mirror.sh up 600 50 20 for a timed run)
set -u

export PATH=/opt/homebrew/bin:$PATH
D="-s ${MIRROR_SERIAL:-987654321ABCDEF}"
export D
HERE="$(cd "$(dirname "$0")" && pwd)"
MAC="$HERE/mac"
LOGDIR="${MIRROR_LOGDIR:-${TMPDIR:-/tmp}/g3mirror}"
SENDER_LOG="$LOGDIR/maccap.log"
# The panel app keeps its own MIRROR_LOGDIR; `status` typed in a terminal must
# report the sender that is actually running, not a stale line from another run.
SENDER_LOG_APP="$HOME/Library/Logs/GogglesStream/maccap.log"
ALPHA_PID="$LOGDIR/alpha.pid"
mkdir -p "$LOGDIR"

PANEL_RATE="100.079187"
# Default: whole display (stable in fullscreen).  MIRROR_WINDOW=Uncrashed
# opts into window capture.
WINDOW="${MIRROR_WINDOW-}"
# Window mode: the capture includes the title bar, so cut it off and keep the
# game's own pixels.  With a 960x540-point window that is a 1:1 path into the
# 1920x1080 panel: no letterbox, no resampling.  Set MIRROR_WINDOW_CROP=off to
# keep the old letterboxed behaviour, or give a point count.
WINDOW_CROP="${MIRROR_WINDOW_CROP:-auto}"
DEFAULT_MBPS="${MIRROR_MBPS:-30}"
CODEC="${MIRROR_CODEC:-avc}"
case "$CODEC" in
    avc|hevc) ;;
    *) echo "MIRROR_CODEC must be avc or hevc (got '$CODEC')" >&2; exit 2 ;;
esac

sender_running() { pgrep -f "maccap_vt" >/dev/null 2>&1; }

adb_ok() { adb $D shell 'echo ok' >/dev/null 2>&1; }

require_adb() {
    adb_ok && return 0
    echo "   adb is not answering. Power-on unlock is one-shot:" >&2
    echo "   python3 tools/enable_adb.py --enable   (from the repository root)" >&2
    return 1
}

# fps < 100 paces the stream at that rate; 100 locks the pacer to the panel's
# exact 100.079187 Hz.  Anything above 100 still paces at the panel rate -- the
# gate then just drops surplus captures.
stream_rate() {
    local fps="$1"
    if [ "$fps" -lt 100 ] 2>/dev/null; then echo "$fps"; else echo "$PANEL_RATE"; fi
}

start_sender() {
    local fps="$1" mbps="$2" rate
    rate="$(stream_rate "$fps")"
    # bash 3.2 + set -u: "${arr[@]}" on an empty array is "unbound variable",
    # hence the ${arr[@]+"${arr[@]}"} form for the optional argument lists.
    if [ -n "$WINDOW" ]; then
        local crop=()
        [ "$WINDOW_CROP" != "off" ] && crop=(--window-crop-top "$WINDOW_CROP")
        ( cd "$MAC" && exec ./maccap_vt --fps "$fps" --rate "$rate" \
            --bitrate-mbps "$mbps" --keyframe-seconds "${MIRROR_KEYFRAME:-30}" --duration 0 \
            --codec "$CODEC" --window "$WINDOW" \
            ${crop[@]+"${crop[@]}"} ) \
            >> "$SENDER_LOG" 2>&1 < /dev/null &
    else
        ( cd "$MAC" && exec ./maccap_vt --fps "$fps" --rate "$rate" \
            --bitrate-mbps "$mbps" --keyframe-seconds "${MIRROR_KEYFRAME:-30}" --duration 0 \
            --codec "$CODEC" ) \
            >> "$SENDER_LOG" 2>&1 < /dev/null &
    fi
    sleep 3
}

# The receiver is a file we own: keep the copy in the goggles in step with
# g3/g3live.bin.  A mismatched pair is the worst failure mode (the new sender's
# length word carries a protocol bit the old receiver rejects), so the check is
# by content, not by "it is running".
deploy_receiver() {
    local local_md5 device_md5
    local_md5="$(md5 -q "$HERE/g3/g3live.bin" 2>/dev/null)"
    device_md5="$(adb $D shell 'md5sum /data/local/tmp/g3live 2>/dev/null' 2>/dev/null | tr -d '\r' | cut -d' ' -f1)"
    if [ -n "$local_md5" ] && [ "$local_md5" = "$device_md5" ]; then
        # Content matches, but the exec bit is device state, not content: every
        # `adb push` lands as mode 0644 (builds/restore.sh does one), and the
        # receiver then dies with "exec ./g3live: Permission denied" while the
        # md5 still says everything is fine.  Check it explicitly.
        adb $D shell 'test -x /data/local/tmp/g3live || chmod 755 /data/local/tmp/g3live' >/dev/null 2>&1
        return 0
    fi
    echo "   deploying receiver (${device_md5:-missing} -> ${local_md5:0:12})"
    adb $D push "$HERE/g3/g3live.bin" /data/local/tmp/g3live >/dev/null 2>&1 || {
        echo "   push failed; keeping whatever is on the goggles" >&2
        return 1
    }
    adb $D shell 'chmod 755 /data/local/tmp/g3live' >/dev/null 2>&1
    adb $D shell 'for p in $(pidof g3live); do kill -9 $p; done' >/dev/null 2>&1
    sleep 1
    return 0
}

# Files g3live needs on the device besides the binary: the two LD_PRELOAD
# shims (DUSS debug hub assert, Android log to stderr) and uialpha (clears
# the stock UI's alpha so the video shows through).  Installed units already
# have them; a fresh one gets them from g3/ here, by md5.
deploy_helper() {
    local src="$1" name="$2" mode="$3" lmd5 dmd5
    [ -f "$src" ] || { echo "   missing $src" >&2; return 1; }
    lmd5="$(md5 -q "$src" 2>/dev/null)"
    dmd5="$(adb $D shell "md5sum /data/local/tmp/$name 2>/dev/null" 2>/dev/null | tr -d '\r' | cut -d' ' -f1)"
    if [ -n "$lmd5" ] && [ "$lmd5" = "$dmd5" ]; then
        adb $D shell "chmod $mode /data/local/tmp/$name" >/dev/null 2>&1
        return 0
    fi
    echo "   deploying $name"
    adb $D push "$src" "/data/local/tmp/$name" >/dev/null 2>&1 || {
        echo "   push $name failed" >&2
        return 1
    }
    adb $D shell "chmod $mode /data/local/tmp/$name" >/dev/null 2>&1
}

deploy_helpers() {
    deploy_helper "$HERE/g3/libfake_inotify.so" libfake_inotify.so 644
    deploy_helper "$HERE/g3/liblogshim.so" liblogshim.so 644
    deploy_helper "$HERE/g3/uialpha" uialpha 755
}

start_receiver() {
    deploy_receiver
    deploy_helpers || true
    if adb $D shell 'pidof g3live' 2>/dev/null | grep -q .; then
        local running
        running="$(adb $D shell 'cat /data/local/tmp/g3live.codec 2>/dev/null' 2>/dev/null | tr -d '\r\n')"
        if [ "$running" = "$CODEC" ]; then
            echo "   receiver already running ($CODEC)"
            return 0
        fi
        echo "   receiver codec $running -> $CODEC: restarting"
        adb $D shell 'for p in $(pidof g3live); do kill -9 $p; done' >/dev/null 2>&1
        sleep 1
    fi
    echo "   starting receiver ($CODEC)"
    adb $D shell "cd /data/local/tmp; (LD_PRELOAD=/data/local/tmp/libfake_inotify.so:/data/local/tmp/liblogshim.so \
        nohup ./g3live 9100 $CODEC > /data/local/tmp/live.log 2>&1 &); sleep 2"
    # A receiver that dies on start leaves the goggles black with no other clue;
    # say why instead of letting the sender reconnect into a void.
    if ! adb $D shell 'pidof g3live' 2>/dev/null | grep -q .; then
        echo "   receiver did not start — /data/local/tmp/live.log:" >&2
        adb $D shell 'tail -3 /data/local/tmp/live.log 2>/dev/null' 2>/dev/null \
            | tr -d '\r' | sed 's/^/   /' >&2
        return 1
    fi
    return 0
}

# The button press repaint problem: re-clear the video plane's alpha forever.
# The keeper runs under a fixed argv[0] so that any mirror.sh invocation can
# find and stop it, even one that uses a different MIRROR_LOGDIR (the app and
# the terminal do).
KEEPER_NAME="maccap-alpha-keeper"

alpha_keeper_start() {
    if [ -f "$ALPHA_PID" ] && kill -0 "$(cat "$ALPHA_PID")" 2>/dev/null; then
        return 0
    fi
    if pgrep -f "^$KEEPER_NAME" >/dev/null 2>&1; then
        return 0
    fi
    (
        exec -a "$KEEPER_NAME" bash -c '
            while :; do
                adb $D shell "/data/local/tmp/uialpha 1 0" >/dev/null 2>&1
                sleep 2
            done'
    ) >> "$LOGDIR/alpha.log" 2>&1 < /dev/null &
    echo $! > "$ALPHA_PID"
}

alpha_keeper_stop() {
    if [ -f "$ALPHA_PID" ]; then
        kill "$(cat "$ALPHA_PID")" 2>/dev/null
        rm -f "$ALPHA_PID"
    fi
    pkill -f "^$KEEPER_NAME" 2>/dev/null
    pkill -f "uialpha 1 0" 2>/dev/null
}

# Show the plane even if a button was pressed a moment ago.
alpha_show_now() {
    adb $D shell '/data/local/tmp/uialpha 6 1000' 2>&1 | tail -1 | sed 's/^/   /'
}

sender_log_file() {
    if [ -f "$SENDER_LOG" ] && [ -f "$SENDER_LOG_APP" ]; then
        [ "$SENDER_LOG_APP" -nt "$SENDER_LOG" ] && echo "$SENDER_LOG_APP" || echo "$SENDER_LOG"
    elif [ -f "$SENDER_LOG_APP" ]; then
        echo "$SENDER_LOG_APP"
    else
        echo "$SENDER_LOG"
    fi
}

sender_status_line() {
    tail -1 "$(sender_log_file)" 2>/dev/null | sed 's/^/   /'
}


case "${1:-up}" in
    up)
        FPS="${2:-100}"
        MBPS="${3:-$DEFAULT_MBPS}"
        echo "== goggles:"
        require_adb || exit 1
        echo "   connected"
        echo "== port forward"
        adb $D forward tcp:9100 tcp:9100 >/dev/null || exit 1
        start_receiver || { echo "receiver is not running — the goggles stay black" >&2; exit 1; }
        if sender_running; then
            pkill -f "maccap_vt" 2>/dev/null
            sleep 1
        fi
        echo "== starting sender (${FPS}fps, ${MBPS}Mbps, codec $CODEC${WINDOW:+, window $WINDOW})"
        start_sender "$FPS" "$MBPS"
        alpha_keeper_start
        grep -E "window crop:|capturing window" "$SENDER_LOG" | tail -2 | sed 's/^maccap_vt: /   /'
        echo "== making the UI planes transparent (and keeping them that way)"
        alpha_show_now
        echo "== sender:"
        sender_status_line
        ;;
    status)
        sender_running && echo "sender:  running ($(pgrep -f maccap_vt | tr '\n' ' '))" || echo "sender:  not running"
        if adb $D shell 'pidof g3live' 2>/dev/null | grep -q .; then
            echo "receiver: running"
        else
            echo "receiver: not running"
            # The usual silent killer: an adb push (builds/restore.sh does one)
            # leaves the binary at 0644, so it exists, matches by md5, and still
            # cannot be exec'd — the goggles just stay black.
            if [ "$(adb $D shell 'test -x /data/local/tmp/g3live && echo yes || echo no' 2>/dev/null | tr -d '\r')" != "yes" ]; then
                echo "          /data/local/tmp/g3live is not executable (adb push leaves 0644) — ./mirror.sh video fixes it"
            fi
        fi
        if [ -f "$ALPHA_PID" ] && kill -0 "$(cat "$ALPHA_PID")" 2>/dev/null; then
            echo "alpha:   keeper running (pid $(cat "$ALPHA_PID"))"
        elif pgrep -f "^$KEEPER_NAME" >/dev/null 2>&1; then
            # The keeper is found by its fixed argv[0]: the app and the CLI use
            # different MIRROR_LOGDIRs, so the other side's pid file is not ours.
            echo "alpha:   keeper running (pid $(pgrep -f "^$KEEPER_NAME" | head -1), other logdir)"
        else
            echo "alpha:   keeper not running"
        fi
        send_codec="$(grep -o 'codec=[a-z]*' "$(sender_log_file)" 2>/dev/null | tail -1 | cut -d= -f2)"
        rcv_codec="$(adb $D shell 'cat /data/local/tmp/g3live.codec 2>/dev/null' 2>/dev/null | tr -d '\r\n')"
        echo "codec:   sender ${send_codec:-?}, receiver ${rcv_codec:-?}"
        [ -f BUILD ] && echo "build:   $(cat BUILD)"
        echo "sender last line:"
        sender_status_line
        echo "receiver last lines:"
        adb $D shell 'grep -E "g3live|timing|render" /data/local/tmp/live.log 2>/dev/null | tail -6' 2>/dev/null \
            | tr -d '\r' | sed 's/^/   /'
        ;;
    stop)
        if pkill -f "maccap_vt" 2>/dev/null; then echo "sender stopped"; else echo "sender not running"; fi
        alpha_keeper_stop
        echo "alpha keeper stopped"
        adb $D shell 'for p in $(pidof g3live); do kill -9 $p; done' 2>/dev/null
        echo "receiver stopped"
        ;;
    video)
        require_adb || exit 1
        adb $D forward tcp:9100 tcp:9100 >/dev/null || exit 1
        start_receiver || { echo "receiver is not running — the goggles stay black" >&2; exit 1; }
        if ! sender_running; then
            echo "== starting sender (indefinite, $PANEL_RATE fps, ${DEFAULT_MBPS}Mbps)"
            start_sender 100 "$DEFAULT_MBPS"
        fi
        alpha_keeper_start
        echo "== clearing UI alpha (video plane on top)"
        alpha_show_now
        alpha_keeper_start
        echo "== sender:"
        sender_status_line
        ;;
    fps)
        NEW_FPS="${2:-100}"
        NEW_MBPS="${3:-$DEFAULT_MBPS}"
        require_adb || exit 1
        adb $D forward tcp:9100 tcp:9100 >/dev/null || exit 1
        pkill -f "maccap_vt" 2>/dev/null
        sleep 1
        start_sender "$NEW_FPS" "$NEW_MBPS"
        adb $D shell '/data/local/tmp/uialpha 6 1000' >/dev/null 2>&1
        echo "== sender restarted at ${NEW_FPS} fps, ${NEW_MBPS} Mbit/s"
        sender_status_line
        ;;
    hold)
        echo "keeping the Mac stream visible (Ctrl-C to stop)"
        while :; do
            adb $D shell '/data/local/tmp/uialpha 1 0' >/dev/null 2>&1
            sleep 2
        done
        ;;
    *)
        sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//' >&2
        exit 2
        ;;
esac
