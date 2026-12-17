#!/bin/bash
# x1e-powerprobe: samples the X1E drivers' own readings every few seconds and appends them to a text file.
# Read-only: nothing is changed, nothing is written but that file.
#
#   bash x1e-powerprobe.sh <label> [seconds=120] [interval=10]
#
# -> ./x1e-powerprobe-<label>.txt: a header, then one line per sample with
#    temperature, the three CPU clusters' frequency and utilisation, governor mode, the memory bus (MEMLAT) status,
#    the Wi-Fi driver's interrupt / worker / station counters, en0's packet counters, the battery, overall CPU usage
#    and the six processes using the most CPU. At the end the kernel's own GPU and display summaries of the run are
#    appended as one block (from the unified log; only read).
label=${1:?usage: bash x1e-powerprobe.sh <label> [seconds=120] [interval=10]}
secs=${2:-120}
gap=${3:-10}
out=x1e-powerprobe-$label.txt
{
    echo "=== x1e-powerprobe $label  start $(date '+%F %T')  seconds=$secs interval=$gap"
    echo "bootargs: $(sysctl -n kern.bootargs 2>/dev/null)"
    echo "os: $(sw_vers -productVersion 2>/dev/null) $(sw_vers -buildversion 2>/dev/null)   uptime: $(uptime 2>/dev/null)"
    echo "power: $(pmset -g batt 2>/dev/null | tr -s ' ' | tr '\n' ' ') | $(pmset -g adapter 2>/dev/null | tr -s ' ' | tr '\n' ' ')"
} >> "$out"
end=$(( $(date +%s) + secs ))
n=0
while [ "$(date +%s)" -lt "$end" ]; do
    n=$((n + 1))
    temp=$(sysctl -n debug.x1e_tsens 2>/dev/null || echo n/a)
    cpu=$(sysctl -n debug.x1e_cpufreq_clusters 2>/dev/null || echo n/a)
    gov=$(sysctl -n debug.x1e_cpufreq_gov 2>/dev/null || echo n/a)
    mem=$(sysctl -n debug.x1e_memlat_status 2>/dev/null || echo n/a)
    wifi=$(sysctl -b debug.x1e_wifi_stats 2>/dev/null | grep -E '^(irq|worker|station):' | tr -s ' \n' '  ')
    en0=$(netstat -ibI en0 2>/dev/null | awk '/<Link/ {print "Ipkts=" $5 " Opkts=" $7; exit}')
    batt=$(ioreg -rn AppleSmartBattery -w0 2>/dev/null |
        grep -E '"(Voltage|Amperage|InstantAmperage|CurrentCapacity|MaxCapacity|ExternalConnected|IsCharging)"' | tr -s ' \n' '  ')
    top=$(top -l 2 -s 1 -n 6 -o cpu -stats command,cpu 2>/dev/null)
    usage=$(printf '%s\n' "$top" | grep 'CPU usage' | tail -1 | tr -s ' ')
    procs=$(printf '%s\n' "$top" | tail -n 6 | tr -s ' ' | tr '\n' ';')
    echo "sample $n t=$(date '+%H:%M:%S') | temp: $temp | cpu: $cpu gov=$gov | mem: $mem | wifi: $wifi | en0: $en0 | batt: $batt |$usage | top: $procs" >> "$out"
    sleep "$gap"
done
echo "=== kernel GPU / display lines of the last $((secs + 60)) s (read from the unified log)" >> "$out"
/usr/bin/log show --last "$((secs + 60))s" --style compact \
    --predicate 'process == "kernel" AND (eventMessage CONTAINS "perf(5s)" OR eventMessage CONTAINS "frames in a second" OR eventMessage CONTAINS "swaps submitted")' >> "$out" 2>&1
echo "=== end $label  $(date '+%H:%M:%S')" >> "$out"
echo "wrote $out ($n samples)"
