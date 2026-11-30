#!/usr/bin/env bash
# Issue #14: Ctrl-C im Terminal muss den Lauf anhalten.
#
# Befund im Ernstfall: rsync bekommt SIGINT, endet mit rc 20 ("received
# SIGINT") - es stirbt also nicht AM Signal. Die bash-Huelle des Workers sah
# einen gewoehnlichen Fehlschlag, wiederholte den Chunk, und xargs nahm weitere.
# 27 s nach Ctrl-C liefen vier neue rsync.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
. "$_Here/lib/daemon.sh"

_TmpRoot="$(mktemp -d)"
export TMPDIR="$_TmpRoot"
trap 'd_stop; rm -rf "$_TmpRoot"' EXIT

# ---- Einheit: Worker mit rsync rc 20 ------------------------------------------
W2U_LIB_ONLY=1 . "$_Root/pull.sh"
_Stub="$_TmpRoot/stub"
mkdir -p "$_Stub"
cat > "$_Stub/rsync20" <<'EOF'
#!/bin/sh
echo x >> "$W2U_TEST_CALLS"
exit 20
EOF
chmod +x "$_Stub/rsync20"
export W2U_TEST_CALLS="$_TmpRoot/calls"
: > "$W2U_TEST_CALLS"
_RsyncBin="$_Stub/rsync20"
_ParSrc="rsync://127.0.0.1:1/m"
_ParDst="$_TmpRoot/dst"
mkdir -p "$_ParDst"
_TmpDir="$_TmpRoot/tmp"
mkdir -p "$_TmpDir"
_LogDir="$_TmpRoot/logs"
mkdir -p "$_LogDir"
_ResultFile="$_TmpRoot/results"
: > "$_ResultFile"
_MaxRetry=3
_RetryPause=0
_I=1
: > "$_TmpRoot/list"
while [ "$_I" -le 8 ]; do
    echo "o$_I" > "$_TmpRoot/chunk.$_I"
    echo "$_TmpRoot/chunk.$_I" >> "$_TmpRoot/list"
    _I=$((_I + 1))
done
( w2u_run_list "$_TmpRoot/list" 2 ) >/dev/null 2>&1
_Calls="$(grep -c . "$W2U_TEST_CALLS")"
[ "$_Calls" -le 2 ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "rc 20: kein Wiederholen, xargs nimmt keine weiteren Chunks (rsync-Aufrufe: $_Calls, hoechstens 2)"
t_assert_eq "0" "$(grep -c . "$_ResultFile")" "abgebrochener Chunk hinterlaesst keine Ergebniszeile (gilt als nicht uebertragen)"

# Gegenprobe: ein gewoehnlicher Fehler (rc 23) wird weiter wiederholt.
cat > "$_Stub/rsync23" <<'EOF'
#!/bin/sh
echo x >> "$W2U_TEST_CALLS"
exit 23
EOF
chmod +x "$_Stub/rsync23"
_RsyncBin="$_Stub/rsync23"
: > "$W2U_TEST_CALLS"
: > "$_ResultFile"
head -n 1 "$_TmpRoot/list" > "$_TmpRoot/list1"
( w2u_run_list "$_TmpRoot/list1" 1 ) >/dev/null 2>&1
t_assert_eq "3" "$(grep -c . "$W2U_TEST_CALLS")" "rc 23 wird bis _MaxRetry wiederholt"

# ---- Ganzer Lauf: SIGINT an die Prozessgruppe -----------------------------------
if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi
_Src="$_TmpRoot/src"
_I=1
while [ "$_I" -le 12 ]; do
    mkdir -p "$_Src/A/NAME/$_I"
    echo "datei $_I" > "$_Src/A/NAME/$_I/f.txt"
    _I=$((_I + 1))
done
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi
# Langsames rsync fuer die Uebertragung der Chunks (wie ein grosser Ordner),
# alles andere (Listing, Sweep) geht an das echte. Auf SIGINT endet es wie das
# echte mit rc 20.
cat > "$_Stub/slow" <<EOF
#!/bin/bash
case " \$* " in
    *" --files-from="*)
        echo "\$\$" >> "$_TmpRoot/slowpids"
        trap 'exit 20' INT TERM
        sleep 60 &
        wait \$!
        exit 20
        ;;
esac
exec "$D_Bin" "\$@"
EOF
chmod +x "$_Stub/slow"
: > "$_TmpRoot/slowpids"
_Z="$_TmpRoot/z"
mkdir -p "$_Z"
set -m
bash "$_Root/pull.sh" --rsync "$_Stub/slow" --jobs 2 "$D_Url/A/NAME" "$_Z" > "$_TmpRoot/out" 2>&1 &
_Pid=$!
set +m
_W=0
while [ "$(grep -c . "$_TmpRoot/slowpids")" -lt 2 ] && [ "$_W" -lt 60 ]; do
    sleep 0.5
    _W=$((_W + 1))
done
t_assert_eq "2" "$(grep -c . "$_TmpRoot/slowpids")" "zwei langsame Worker laufen"
kill -INT -- "-$_Pid" 2>/dev/null
_W=0
while kill -0 "$_Pid" 2>/dev/null && [ "$_W" -lt 20 ]; do
    sleep 0.5
    _W=$((_W + 1))
done
kill -0 "$_Pid" 2>/dev/null && _Alive=ja || _Alive=nein
t_assert_eq "nein" "$_Alive" "pull.sh ist 10 s nach Ctrl-C beendet"
wait "$_Pid"
_Rc=$?
t_assert_rc 130 "$_Rc" "Ctrl-C: rc 130"
# Laenger als die Wiederholpause (_RetryPause=5): ein Worker, der den Chunk
# wiederholen wollte, haette sich bis dahin gemeldet.
sleep 8
_Live=0
while read -r _P; do
    kill -0 "$_P" 2>/dev/null && _Live=$((_Live + 1))
done < "$_TmpRoot/slowpids"
t_assert_eq "0" "$_Live" "kein Worker-rsync laeuft mehr"
t_assert_eq "2" "$(grep -c . "$_TmpRoot/slowpids")" "nach Ctrl-C startet kein neuer Chunk"
kill -KILL -- "-$_Pid" 2>/dev/null

# ---- Nur ein rsync bekommt das Signal (pull.sh selbst nicht) -----------------
# Der Lauf darf nicht einstroemig im Sweep weitermachen, sondern endet mit rc 1;
# als Dienst startet systemd ihn neu, wieder parallel.
cat > "$_Stub/once20" <<EOF
#!/bin/bash
case " \$* " in
    *" --files-from="*)
        exit 20
        ;;
esac
exec "$D_Bin" "\$@"
EOF
chmod +x "$_Stub/once20"
_Z="$_TmpRoot/z2"
mkdir -p "$_Z"
_Out="$(bash "$_Root/pull.sh" --rsync "$_Stub/once20" --jobs 2 "$D_Url/A/NAME" "$_Z" 2>&1)"
_Rc=$?
t_assert_rc 1 "$_Rc" "einzelnes rsync rc 20: Lauf endet mit rc 1"
t_assert_contains "$_Out" "von aussen abgebrochen" "Meldung nennt den Abbruch"
case "$_Out" in
    *"ERGEBNIS:"*) _Has=ja ;;
    *) _Has=nein ;;
esac
t_assert_eq "nein" "$_Has" "kein Sweep, kein Urteil"

t_summary
