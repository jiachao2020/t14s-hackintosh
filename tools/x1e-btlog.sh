#!/bin/sh
# x1e-btlog: one-boot diagnostics relay. Everything gathered here is copied into the kernel log through
# debug.x1e_ulog (X1EBluetooth), so tools/fetch-xnu-log.sh brings it back to Linux with the next kernel log.
# macOS keeps neither the unified log nor crash reports on this machine's data volume.
#
# What it relays, each part bounded:
#   btlog|start/stop        this daemon's lifetime; start carries the head and the tail of kern.bootargs (which menu entry
#                           was booted) and whether the display driver's timing log could be switched on
#   snap|<tag>|...          kern.hv_vmm_present, the Bluetooth driver's tty/HCI counters, the launchd state (pid, last exit
#                           code, number of runs) of bluetoothd, of both BlueTool jobs, of WindowServer and of airportd,
#                           the Wi-Fi driver's station and data-path counters, what ifconfig says about en0, and the
#                           display driver's swap, flip and vsync counters (IORegistry): at start, at 30 s, every 30 s to
#                           the third minute, every minute to the tenth, and at shutdown
#   ring|<tag>|...          the tails of the drivers' own log rings, with the snapshots at 1, 2, 5 and 8 minutes and at
#                           shutdown
#   ioreg|<label>|...       the device-tree and IORegistry facts that decide bluetoothd's transport, and en0's address
#   show|... bshow|...      what WindowServer (show) and the Bluetooth processes (bshow) logged since boot (log show)
#   live|...                WindowServer's lines from here on (log stream): the first forty whatever they are, then
#                           errors and faults, and the rest when they speak of the display path; each is relayed the
#                           moment it is written
#   btl|...                 the Bluetooth processes' lines from here on, without their routine XPC session traffic
# The display driver's own 2 s / 10 s summaries (swap_wait calls and busy replies, swaps shown, ticks stalled, DPU vsync
# interrupts and flips) go to the kernel log by themselves once debug.x1e_vbl_log is 1; this job sets it.
# The unified log is read at default level: v13's two info-level streams (800 + 1200 lines) spent the kernel's whole relay
# in 73 s, and the snapshots that followed never came back. The kernel takes 200 columns per line and 256 KiB per boot.
# Every line is counted here, by each stream, and past 200 KiB only the stop line and the last snapshot go out.
PATH=/usr/bin:/bin:/usr/sbin:/sbin
RELAY=debug.x1e_ulog
BT_PROCS='process == "bluetoothd" OR process == "BlueTool" OR process == "x1e-bluetool" OR process == "bluetoothmanagerd"'
WS_PROCS='process == "WindowServer"'
DISP='*X1EPresentLatch*|*X1ESwapWait*|*X1ESurfFence*|*X1EDpuFlips*|*X1EDpuIrqCount*|*X1EDpuIrqEnabled*|*X1EIomfb273Swaps*|*X1EDpuFlipFallbacks*'
STREAMS='main ticker live btl show bshow'
NL='
'
DIR=/tmp/x1e-btlog.$$
STREAM=main
BACKFILL_PID=
WS_PID=
BT_PID=
TICKER_PID=
STOPPED=
OWN=0             # columns this shell has sent
OTHERS=0          # columns the other streams had sent when this shell last looked
DROPPED=0         # lines this shell did not send because of the limits
OTHERDROPPED=0    # the lines the other streams did not send
MATCHED=0         # lines the last put_out pattern matched
BUF=
KEEPALL=          # set while the last snapshot goes out
SOFT=200000       # columns the kernel has taken: past this only kept lines go out
HARD=245000       # past this nothing does

others() {
    # The streams are pipelines, so each runs in a shell of its own and keeps its two counts in a file (its columns, the
    # lines it dropped); this adds theirs up. A stream that has not sent anything has no file, or one still being written.
    OTHERS=0
    OTHERDROPPED=0
    for s in $STREAMS; do
        [ "$s" = "$STREAM" ] && continue
        [ -f "$DIR/c.$s" ] || continue
        v=0
        w=0
        {
            read -r v || v=0
            read -r w || w=0
        } < "$DIR/c.$s"
        OTHERS=$((OTHERS + v))
        OTHERDROPPED=$((OTHERDROPPED + w))
    done
    return 0
}

send() {
    # One sysctl write per chunk, the kernel taking 8 KiB a write. With no such node (an older kernel) nothing is
    # relayed and nothing breaks.
    [ -n "$1" ] && /usr/sbin/sysctl -w "$RELAY=$1" >/dev/null 2>&1
    return 0
}

publish() {
    # This stream's two counts, for the other streams to read. Written by rename, so that nobody reads half of it.
    printf '%s\n%s\n' "$OWN" "$DROPPED" > "$DIR/c.$STREAM.new" 2>/dev/null &&
        mv -f "$DIR/c.$STREAM.new" "$DIR/c.$STREAM" 2>/dev/null
    return 0
}

flush() {
    if [ -n "$BUF" ]; then
        send "$BUF"
        BUF=
    fi
    others
    publish
    return 0
}

put() {
    # put [keep] <line>: queues one line, cut to the kernel's 200 columns. Kept lines pass the soft limit (the stop line,
    # the last snapshot); nothing passes the hard one.
    if [ "${1-}" = keep ]; then
        keep=1
        shift
    else
        keep=$KEEPALL
    fi
    line=$1
    [ -n "$line" ] || return 0
    if [ ${#line} -gt 200 ]; then
        line=$(printf '%s\n' "$line" | cut -c1-200)
    fi
    used=$((OWN + OTHERS + ${#line}))
    if [ "$used" -lt "$HARD" ] && { [ "$used" -lt "$SOFT" ] || [ -n "$keep" ]; }; then
        BUF=$BUF$line$NL
        OWN=$((OWN + ${#line}))
        [ ${#BUF} -lt 7000 ] || flush
    else
        DROPPED=$((DROPPED + 1))
        publish
    fi
    return 0
}

put_out() {
    # put_out <prefix> <pattern> <text>: the text's lines that the pattern matches ("*" takes them all), each as
    # prefix+line. Leading blanks go, ioreg indents its properties.
    prefix=$1
    pattern=$2
    text=$3
    saved=$IFS
    IFS=$NL
    set -f
    MATCHED=0
    for line in $text; do
        line=${line#"${line%%[![:space:]]*}"}
        [ -n "$line" ] || continue
        match "$line" "$pattern" || continue
        put "$prefix$line"
        MATCHED=$((MATCHED + 1))
    done
    set +f
    IFS=$saved
    return 0
}

match() {
    # match <line> <pattern>: true when the line matches one of the pattern's alternatives, shell patterns joined with
    # "|". A case pattern read from a variable takes that "|" for a letter, so the alternatives are tried one by one.
    line=$1
    while [ -n "$2" ]; do
        case "$2" in
        *'|'*)
            alt=${2%%|*}
            rest=${2#*|}
            ;;
        *)
            alt=$2
            rest=
            ;;
        esac
        # shellcheck disable=SC2254  # the pattern is the point
        case "$line" in
        $alt) return 0 ;;
        esac
        set -- "$line" "$rest"
    done
    return 1
}

lines() {
    # lines <prefix> <pattern> <command...>: put_out over the command's output, errors included. The command runs alone,
    # not in a pipeline: put must run in this shell.
    prefix=$1
    pattern=$2
    shift 2
    put_out "$prefix" "$pattern" "$("$@" 2>&1)"
}

kill_tree() {
    # kill_tree <pid>: a background job's process and, below it, what it started. Killing the job alone leaves `log stream`
    # alive with its pipeline's write end, and what relay held for it never arrives.
    for child in $(/usr/bin/pgrep -P "$1" 2>/dev/null); do
        kill_tree "$child"
    done
    kill "$1" 2>/dev/null
    return 0
}

stop_job() {
    # A job that never started has no pid.
    [ -n "$1" ] && kill_tree "$1"
    return 0
}

bt_noise() {
    # bluetoothd's routine XPC session traffic, most of what it logs; everything else is kept.
    case "$1" in
        *"Received XPC"*|*"Handled XPC"*|*"CBMsgId"*|*"activating connection"*|*"session attached"*|*"Attached session"*|\
        *"Registering "*|*"tccRequired"*|*"ReadyForTCC"*|*"TCC Done"*|*"Overriding"*|*"state updated"*|\
        *"Power state changed"*|*"GetDevices"*|*"Sending the reply"*|*"Done sending"*|*"handle-identifier"*|\
        *"XpcMBFramework"*|*"BTSessionMsgHandler"*|*"Failed to retrieve signing"*|*"invalidated because"*|\
        *"XPC connection ended"*|*"XPC connection start"*|*"needsRestrictedStateOperation"*|*"AppLaunchType"*|\
        *"translate identifier"*|*"Foreground App"*|*"Membership API"*)
            return 0
            ;;
    esac
    return 1
}

ws_noise() {
    # WindowServer at default level: errors and faults always; other lines only when they speak of the display path.
    # A line without the timestamp every log line starts with is log(1) itself speaking: its two header lines are
    # dropped here, anything else is kept, or a stream that never started would leave no word of why.
    line=$1
    case "$line" in
    20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]" "*) ;;
    *Timestamp*|*Filtering*) return 0 ;;
    *) return 1 ;;
    esac
    set -- $line
    case "${3-}" in
        E|F) return 1 ;;
    esac
    case "$line" in
        *Timestamp*|*Filtering*|*IOMFB*|*IOMfb*|*unready*|*stuck*|*stall*|*"timed out"*|*timeout*|*delayed*|*swap*|\
        *Swap*|*fence*|*Fence*|*brightness*|*Brightness*|*vsync*|*vblank*|*VBL*|*GPU*|*display*|*Display*)
            return 1
            ;;
    esac
    return 0
}

relay() {
    # relay <tag> <max lines> <filter> [<free>]: stdin, line by line, as "<tag>|<line>", each sent as it comes. Batching
    # held lines back until twenty had arrived; a machine that freezes is switched off by hand, and what was held never
    # came back. A line the filter (a function's name) accepts is dropped, except that the first <free> log lines (those
    # that start with a timestamp) go out whatever they say: a keyword list written without the machine's log at hand
    # must not decide everything. Once the tag's lines are used up the rest are only counted.
    # The last stage of a pipeline, so a shell of its own: it starts with nothing sent, whatever count it inherited.
    tag=$1
    left=$2
    filter=$3
    free=${4-0}
    STREAM=$tag
    OWN=0
    DROPPED=0
    total=0
    while IFS= read -r line; do
        total=$((total + 1))
        [ "$left" -gt 0 ] || continue
        [ -n "$line" ] || continue
        dated=
        case "$line" in
        20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]" "*)
            dated=1
            ;;
        esac
        if [ "$free" -gt 0 ] && [ -n "$dated" ]; then
            free=$((free - 1))
        else
            "$filter" "$line" && continue
        fi
        left=$((left - 1))
        put "$tag|$line"
        flush
    done
    put "$tag|end ($total lines)"
    flush
    return 0
}

job() {
    # job <label>: the launchd facts of one system job, on one line.
    /bin/launchctl print "system/$1" 2>&1 |
        grep -E '^[[:space:]]*(state|pid|last exit code|runs) = |Could not find' |
        tr -s '\t' ' ' | tr '\n' ';' | sed 's/; $//'
}

snap() {
    # snap <tag>. Read together, the display lines tell a frozen desktop apart: swap_wait calls still counting means
    # WindowServer still asks about its swaps, the vsync interrupt count still counting means the display's work loop still
    # runs (it is what publishes these), and a latch left pending is a flip that never landed.
    tag=$1
    flush
    put "snap|$tag|$(date '+%F %T') hv_vmm_present=$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>&1)"
    lines "snap|$tag|bt " 'mode=*|uart:*|qca:*|hci:*|le_scan:*|irq:*|tty:*|h4:*' /usr/sbin/sysctl -b debug.x1e_bt_stats
    put "snap|$tag|bluetoothd $(job com.apple.bluetoothd)"
    put "snap|$tag|AppleBlueTool $(job com.apple.BlueTool)"
    put "snap|$tag|x1e-bluetool $(job org.x1e.bluetool)"
    put "snap|$tag|WindowServer $(job com.apple.WindowServer)"
    # Whether airportd runs at all: v13 and v14 asked the kernel's sampler for airportd and got not one line.
    put "snap|$tag|airportd $(job com.apple.airportd)"
    lines "snap|$tag|if " 'en0:*|ether*|inet*|status*' /sbin/ifconfig en0
    lines "snap|$tag|wifi " 'station:*|link:*|tx:*|txq:*|rx:*|rings:*' /usr/sbin/sysctl -b debug.x1e_wifi_stats
    lines "snap|$tag|disp " "$DISP" /usr/sbin/ioreg -r -c XnuDisplay -w0 -d 1
    flush
}

rings() {
    # rings <tag>: the tails of the drivers' own log rings. Read here and not only at shutdown: a frozen machine is switched
    # off by hand, and the exit path never runs.
    tag=$1
    lines "ring|$tag|a80211 " '*' /bin/sh -c '/usr/sbin/sysctl -b debug.x1e_wifi_a80211_log 2>/dev/null | tail -n 12'
    lines "ring|$tag|bt " '*' /bin/sh -c '/usr/sbin/sysctl -b debug.x1e_bt_log 2>/dev/null | tail -n 12'
    lines "ring|$tag|hci " '*' /bin/sh -c '/usr/sbin/sysctl -b debug.x1e_bt_hci_log 2>/dev/null | tail -n 12'
    flush
}

backfill() {
    # Background: what WindowServer and the Bluetooth processes logged since boot (launchd loads /Library/LaunchDaemons
    # only after its boot tasks, 85 s on this machine), each stream bounded. The watchdog ends `log show` if it hangs;
    # its own output stays out of the pipe, or relay would wait for its sleep instead of seeing end of file.
    (
        /usr/bin/log show --last boot --style compact --predicate "$WS_PROCS" 2>&1 &
        p=$!
        (sleep 60; kill "$p" 2>/dev/null) >/dev/null 2>&1 &
        wait "$p"
    ) | relay show 60 ws_noise 20
    (
        /usr/bin/log show --last boot --style compact --predicate "$BT_PROCS" 2>&1 &
        p=$!
        (sleep 60; kill "$p" 2>/dev/null) >/dev/null 2>&1 &
        wait "$p"
    ) | relay bshow 120 bt_noise
}

follow_ws() {
    # Background: WindowServer's unified log from now on. log stream ends when logd goes away, so try a few times, but
    # not once this job is stopping (its stop kills the stream, which would look like an end).
    attempt=0
    while [ "$attempt" -lt 3 ] && [ -z "$STOPPED" ]; do
        attempt=$((attempt + 1))
        /usr/bin/log stream --level default --style compact --predicate "$WS_PROCS" 2>&1 | relay live 240 ws_noise 40
        [ -n "$STOPPED" ] || sleep 5
    done
}

follow_bt() {
    # Background: the Bluetooth processes' unified log from now on.
    attempt=0
    while [ "$attempt" -lt 3 ] && [ -z "$STOPPED" ]; do
        attempt=$((attempt + 1))
        /usr/bin/log stream --level default --style compact --predicate "$BT_PROCS" 2>&1 | relay btl 160 bt_noise
        [ -n "$STOPPED" ] || sleep 5
    done
}

ticker() {
    # Background: a snapshot at 30 s, then every 30 s to the third minute and every minute to the tenth (v15's freeze came
    # 28 s after this job started, 18 s after the login); the drivers' rings with the 1, 2, 5 and 8 minute snapshots. A
    # frozen machine is switched off by hand, so the last snapshot before that is all there is. A count of its own: the
    # main shell and this one would otherwise not see each other's columns, and both limit what they send. A shell of its
    # own, so it starts with nothing sent, whatever count it inherited.
    STREAM=ticker
    OWN=0
    DROPPED=0
    t=0
    for due in 30 60 90 120 180 240 300 360 420 480 540 600; do
        sleep $((due - t))
        t=$due
        snap "t+$((due / 60))m$((due % 60))s"
        case "$due" in
            60|120|300|480) rings "t+$((due / 60))m$((due % 60))s" ;;
        esac
    done
}

onexit() {
    # launchd's SIGTERM at shutdown, or the end of the streams: the last snapshot and the drivers' rings. Everything
    # this script waits for is a background job, so the trap runs at once, well inside ExitTimeOut.
    [ -z "$STOPPED" ] || return 0
    STOPPED=1
    trap '' TERM HUP INT
    stop_job "$WS_PID"
    stop_job "$BT_PID"
    stop_job "$BACKFILL_PID"
    stop_job "$TICKER_PID"
    KEEPALL=1
    snap final
    rings final
    put "btlog|stop $(date '+%F %T'): $(($OWN + $OTHERS)) columns counted, $(($DROPPED + $OTHERDROPPED)) lines past the limit"
    flush
    rm -f "$DIR"/c.* 2>/dev/null
    rmdir "$DIR" 2>/dev/null
    exit 0
}

mkdir "$DIR" 2>/dev/null
put "btlog|start $(date '+%F %T') job org.x1e.btlog"
lines "btlog|args head: " '*' /bin/sh -c '/usr/sbin/sysctl -n kern.bootargs 2>&1 | cut -c1-160'
lines "btlog|args tail: " '*' /bin/sh -c '/usr/sbin/sysctl -n kern.bootargs 2>&1 | tail -c 160'
# The display driver's timing summaries are off by default, and the experimental entry has no room for x1e-vbl-log=1
# (DarwinBoot takes 1023 characters): switch them on from here, 85 s into the boot, before the login.
/usr/sbin/sysctl -w debug.x1e_vbl_log=1 >/dev/null 2>&1
put "btlog|vbl_log=$(/usr/sbin/sysctl -n debug.x1e_vbl_log 2>&1) (asked for 1)"
flush
trap 'onexit' TERM HUP INT

follow_ws &
WS_PID=$!
follow_bt &
BT_PID=$!
backfill &
BACKFILL_PID=$!
ticker &
TICKER_PID=$!

snap t0
put "btlog|display counters: $MATCHED lines from ioreg -c XnuDisplay"
lines "ioreg|service|" '*' /bin/sh -c '/usr/sbin/ioreg -r -n bluetooth -w0 | grep -E "transport-encoding|transport-speed|local-mac-address|device_type|compatible|Built-In" | head -n 12'
lines "ioreg|dt-bluetooth|" '*' /bin/sh -c '/usr/sbin/ioreg -p IODeviceTree -r -n bluetooth -w0 | grep -E "transport-encoding|transport-speed|local-mac-address|device_type|compatible" | head -n 8'
lines "ioreg|dt-defaults|" '*' /bin/sh -c '/usr/sbin/ioreg -p IODeviceTree -r -n defaults -w0 | grep -E "vmm-present" | head -n 2'
lines "ioreg|dt-chosen|" '*' /bin/sh -c '/usr/sbin/ioreg -p IODeviceTree -r -n chosen -w0 | grep -E "board-id|mac-address-bluetooth0" | head -n 4'
lines "ioreg|en0|" '*' /bin/sh -c '/usr/sbin/ioreg -r -n en0 -w0 | grep -E "IO80211InterfaceRole|IOInterfaceName|IOMACAddress" | head -n 6'
flush

wait "$BACKFILL_PID" "$WS_PID" "$BT_PID" "$TICKER_PID"
onexit
