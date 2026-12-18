#!/usr/bin/env bash
# Issue #24, M1: der Zugriffs-Filter des Waechters gegen ein ECHTES Daemon-Log.
# Der Daemon laeuft mit den ausgelieferten Templates auf allen Adressen; dann
# Verbindungen ueber 127.0.0.1, ::1 und die LAN-Adresse dieses Rechners. Die
# Filterzeile wird aus windows/rsyncd-watch.cmd gezogen (tests/lib/
# waechter_filter.sh) - gezaehlt werden duerfen nur die LAN-Verbindungen.
#
# Annahme (Spec 4.5): Cygwin-rsync schreibt dieselbe Zeile "connect from NAME
# (ADRESSE)" wie dieses rsync (gleicher Quelltext clientserver.c). Eine echte
# Cygwin-Zeile liegt nicht vor.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
. "$_Here/lib/daemon.sh"
. "$_Here/lib/waechter_filter.sh"

if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi

_Dir="$(mktemp -d)"
_Pid=""
w_cleanup() {
    [ -n "$_Pid" ] && kill "$_Pid" 2>/dev/null
    rm -rf "$_Dir"
}
trap w_cleanup EXIT
mkdir -p "$_Dir/src"
echo hallo > "$_Dir/src/datei.txt"

_Port=$(( 9000 + ($$ % 150) ))
_Up=nein
_I=0
while [ "$_I" -lt 10 ]; do
    _Port=$((_Port + 1))
    _I=$((_I + 1))
    rm -f "$_Dir/rsyncd.pid" "$_Dir/rsyncd.log"
    # hosts allow fuer v4 und v6: sonst lehnt der Daemon ::1 ab
    sed 's|@HOSTSALLOW@|0.0.0.0/0 ::/0|' "$_Root/windows/rsyncd.head.template" > "$_Dir/rsyncd.conf"
    printf 'port = %s\n\n' "$_Port" >> "$_Dir/rsyncd.conf"
    sed -e 's|@DRIVE@|c|' -e "s|@PATH@|$_Dir/src|" -e 's|@LABEL@|Test|' -e 's|@IDLEDAYS@|30|' \
        "$_Root/windows/rsyncd.module.template" >> "$_Dir/rsyncd.conf"
    ( cd "$_Dir" && exec "$D_Bin" --daemon --no-detach --config="$_Dir/rsyncd.conf" ) \
        < /dev/null > "$_Dir/start.err" 2>&1 &
    _Pid=$!
    _J=0
    while [ "$_J" -lt 25 ]; do
        [ -f "$_Dir/rsyncd.pid" ] && break
        kill -0 "$_Pid" 2>/dev/null || break
        sleep 0.2
        _J=$((_J + 1))
    done
    if [ -f "$_Dir/rsyncd.pid" ]; then
        _Up=ja
        break
    fi
    kill "$_Pid" 2>/dev/null
    _Pid=""
done
t_assert_eq "ja" "$_Up" "Daemon aus den Templates startet auf allen Adressen"
[ "$_Up" = "ja" ] || t_summary

_Log="$_Dir/rsyncd.log"
"$D_Bin" --contimeout=5 "rsync://127.0.0.1:$_Port/" >/dev/null 2>&1
"$D_Bin" --contimeout=5 --list-only "rsync://127.0.0.1:$_Port/c/" >/dev/null 2>&1
"$D_Bin" --contimeout=5 "rsync://[::1]:$_Port/" >/dev/null 2>&1
_V6=$?
sleep 0.5
t_assert_contains "$(cat "$_Log")" "connect from" "Daemon schreibt connect-Zeilen ins Log"
if [ "$_V6" -eq 0 ]; then
    t_assert_contains "$(cat "$_Log")" "(::1)" "IPv6-Loopback steht als (::1) im Log"
else
    t_skip "kein IPv6-Loopback auf diesem Rechner"
fi
t_assert_eq "0" "$(wf_count "$_Root/windows/rsyncd-watch.cmd" "$_Log")" "M1 nur Loopback-Verbindungen: 0 Zugriffe von aussen"

# LAN-Adresse dieses Rechners (macOS: ipconfig, Linux: hostname -I)
_Lan=""
for _If in en0 en1 en2; do
    [ -n "$_Lan" ] && break
    _Lan="$(ipconfig getifaddr "$_If" 2>/dev/null)" || _Lan=""
done
if [ -z "$_Lan" ]; then
    _Lan="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | grep -v '^127\.' | head -n 1)" || _Lan=""
fi
if [ -z "$_Lan" ]; then
    t_skip "keine LAN-Adresse - LAN-Teil von M1 entfaellt"
    t_summary
fi
_Ok=0
for _K in 1 2 3; do
    "$D_Bin" --contimeout=5 "rsync://$_Lan:$_Port/" >/dev/null 2>&1 && _Ok=$((_Ok + 1))
done
if [ "$_Ok" -ne 3 ]; then
    t_skip "Verbindung ueber die LAN-Adresse $_Lan scheitert (Firewall?) - LAN-Teil von M1 entfaellt"
    t_summary
fi
sleep 0.5
t_assert_contains "$(cat "$_Log")" "($_Lan)" "LAN-Verbindung steht mit Adresse in Klammern im Log"
t_assert_eq "3" "$(wf_count "$_Root/windows/rsyncd-watch.cmd" "$_Log")" "M1 drei LAN-Verbindungen zaehlen, die Loopback-Verbindungen nicht"
"$D_Bin" --contimeout=5 "rsync://127.0.0.1:$_Port/" >/dev/null 2>&1
sleep 0.3
t_assert_eq "3" "$(wf_count "$_Root/windows/rsyncd-watch.cmd" "$_Log")" "M1 eine weitere Waechter-Probe aendert die Zahl nicht"

t_summary
