#!/usr/bin/env bash
# Issue: haengender Daemon auf Windows. Im Ernstfall (192.168.2.246, 2026-12)
# lebte rsync.exe weiter, lauschte auf 873 - und nahm keine Verbindung mehr an,
# nicht einmal von 127.0.0.1. rsyncd-loop.cmd startet nur neu, wenn rsync.exe
# ENDET; so stand der Transfer tagelang. rsyncd-watch.cmd fragt deshalb
# regelmaessig die Modulliste ueber 127.0.0.1 ab und beendet rsync.exe nach
# mehreren Fehlschlaegen in Folge - den Neustart macht die vorhandene Schleife.
#
# Die .cmd laeuft nur auf Windows; hier werden die Schluesselstellen
# festgenagelt. Die Exit-Codes der Probe sind mit rsync 3.5.2 gemessen:
# rc 0 gesund (auch bei vollem "max connections" - die Liste belegt keinen
# Platz), rc 10 abgewiesen, rc 30 nach --timeout, wenn der Port annimmt und
# nie antwortet.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"

_Win="$_Root/windows"
_Loop="$_Win/rsyncd-loop.cmd"
_Watch="$_Win/rsyncd-watch.cmd"

has() {
    if grep -q -- "$2" "$1" 2>/dev/null; then
        printf 'ja'
    else
        printf 'nein'
    fi
}

[ -f "$_Watch" ] && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "windows/rsyncd-watch.cmd existiert"

# ---- Einbindung in die Schleife ----------------------------------------------
t_assert_eq "ja" "$(has "$_Loop" '^start "" /b cmd /c rsyncd-watch.cmd')" "Schleife startet den Waechter im Hintergrund derselben Aufgabe"
# Genau einmal und VOR :Loop - sonst startet jeder Daemon-Neustart einen
# weiteren Waechter.
_WatchLine="$(grep -n 'rsyncd-watch.cmd' "$_Loop" | grep -v '^[0-9]*:::' | head -n 1 | cut -d: -f1)"
_LoopLine="$(grep -n '^:Loop' "$_Loop" | head -n 1 | cut -d: -f1)"
[ -n "$_WatchLine" ] && [ -n "$_LoopLine" ] && [ "$_WatchLine" -lt "$_LoopLine" ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "Waechter startet vor :Loop, also nur einmal je Aufgabe"
t_assert_eq "1" "$(grep -v '^::' "$_Loop" | grep -c 'rsyncd-watch.cmd')" "Waechter wird genau einmal gestartet"

# ---- Probe -------------------------------------------------------------------
t_assert_eq "ja" "$(has "$_Watch" 'bin\\rsync.exe --contimeout=%_ConTimeout% --timeout=%_IoTimeout% rsync://127.0.0.1/')" "Probe: Modulliste ueber 127.0.0.1, mit Verbindungs- und E/A-Timeout"
# Gemini-Review (Konsens): klemmt Cygwin selbst, haengt auch die Probe trotz
# --timeout - und ein Waechter, der auf sie wartet, griffe nie ein. Die Probe
# laeuft deshalb im Hintergrund und meldet Erfolg per Datei; bleibt die nach
# _ProbeWait Sekunden aus, zaehlt das als Fehlschlag.
t_assert_eq "ja" "$(has "$_Watch" 'start "" /b cmd /c "%~f0" probe')" "Probe laeuft im Hintergrund, ein Haenger blockiert den Waechter nicht"
t_assert_eq "ja" "$(has "$_Watch" '^if "%~1"=="probe" goto Probe')" "derselbe Datei-Einstieg fuer die Probe"
t_assert_eq "ja" "$(has "$_Watch" '^set "_ProbeWait=[0-9]*"')" "harte Frist fuer die Probe als Variable"
# Nur exakt rc 0 ist gesund: "if errorlevel 1" waere bei negativem Code falsch.
t_assert_eq "ja" "$(has "$_Watch" '^if not "%errorlevel%"=="0" exit /b 1')" "Probe gilt nur bei rc genau 0 als gesund"
t_assert_eq "ja" "$(has "$_Watch" '^set "_MaxFail=[3-9]"')" "erst nach mindestens 3 Fehlschlaegen in Folge eingreifen"
t_assert_eq "ja" "$(has "$_Watch" '^set "_Every=[0-9]*"')" "Pruefabstand als Variable am Anfang"
_Every="$(sed -n 's/^set "_Every=\([0-9]*\)".*/\1/p' "$_Watch" | head -n 1)"
[ -n "$_Every" ] && [ "$_Every" -ge 120 ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "Pruefabstand mindestens 2 min (wochenlanger Lauf, Log bleibt klein)"
# Zwischen :Healthy und dem naechsten goto muss der Zaehler auf 0 - sonst
# summieren sich vereinzelte Aussetzer ueber Tage zu einem Eingriff.
_Reset="$(awk '/^:Healthy/ { _In = 1; next } _In && /^goto / { exit } _In && /^set "_Fail=0"/ { _N++ } END { print _N + 0 }' "$_Watch")"
t_assert_eq "1" "$_Reset" "ein Erfolg setzt den Zaehler zurueck"

# ---- Eingriff ----------------------------------------------------------------
t_assert_eq "ja" "$(has "$_Watch" '^taskkill /IM rsync.exe /F')" "haengenden Daemon samt Kindern beenden (die Schleife startet neu)"
t_assert_eq "ja" "$(has "$_Watch" '>>"rsyncd.log" echo')" "Eingriff steht im rsyncd.log"
# rsyncd.pid enthaelt die Cygwin-PID, nicht die Windows-PID - fuer taskkill
# unbrauchbar.
t_assert_eq "0" "$(grep -v '^::' "$_Watch" | grep -c 'rsyncd.pid')" "keine Cygwin-PID aus rsyncd.pid fuer taskkill"

# ---- Lebensdauer -------------------------------------------------------------
# STOP-RSYNC-SERVER.cmd loescht die Aufgabe. Ob schtasks /End auch Kinder
# beendet, ist nicht garantiert - der Waechter endet deshalb selbst, sobald die
# Aufgabe weg ist, statt einen spaeter neu gestarteten Server abzuschiessen.
t_assert_eq "ja" "$(has "$_Watch" 'schtasks /Query /TN "win2unix-rsyncd"')" "Waechter prueft, ob die Aufgabe noch existiert"
t_assert_eq "ja" "$(has "$_Watch" 'exit /b')" "Waechter endet ohne Aufgabe"

# ---- cmd-Fallen --------------------------------------------------------------
# Flach mit "if errorlevel" / goto: %errorlevel% in einem (...)-Block wird beim
# Einlesen des Blocks eingesetzt, nicht beim Ausfuehren. Keine Bloecke = keine
# Falle.
# CR vorher weg: auf der CRLF-Datei stuende das \r vor dem '$', und die
# Pruefung waere still immer gruen.
_Blk="$(tr -d '\r' < "$_Watch" | grep -v '^::' | grep -c '($')" || _Blk=0
t_assert_eq "0" "$_Blk" "Waechter ohne (...)-Bloecke"
t_assert_eq "nein" "$(has "$_Watch" 'powershell')" "kein PowerShell (Windows 7, Startzeit)"
_Lf="$(LC_ALL=C grep -c $'[^\r]$' "$_Watch" 2>/dev/null)" || _Lf=0
t_assert_eq "0" "$_Lf" "Waechter: jede Zeile endet mit CRLF"
_NonAscii="$(LC_ALL=C grep -c $'[\x80-\xff]' "$_Watch" 2>/dev/null)" || _NonAscii=0
t_assert_eq "0" "$_NonAscii" "Waechter: nur ASCII"

t_summary
