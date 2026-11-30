#!/usr/bin/env bash
# Statische Pruefungen an START-RSYNC-SERVER.cmd. Die .cmd laesst sich hier
# nicht ausfuehren - was sie dem Anwender sagt und welche Werte sie setzt,
# laesst sich aber am Text festnageln.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"

_Cmd="$_Root/windows/START-RSYNC-SERVER.cmd"

# Issue #8: hosts allow ist IMMER offen. Das /24-Limit hat im ersten Ernstfall
# den legitimen Client ausgesperrt; Modul read only, Firewall-Regel ohnehin
# offen, Maschine wird verschrottet.
if grep -q '^set "_Allow=0\.0\.0\.0/0"' "$_Cmd"; then
    _Open=ja
else
    _Open=nein
fi
t_assert_eq "ja" "$_Open" "hosts allow wird unbedingt (nicht eingerueckt, nicht im if) auf 0.0.0.0/0 gesetzt"

if grep -q '\.0/24' "$_Cmd"; then
    _Sub=ja
else
    _Sub=nein
fi
t_assert_eq "nein" "$_Sub" "keine /24-Subnetze mehr in hosts allow"

# Die bash -c "$(curl ...)"-Form scheitert auf Linux: pull.sh ist groesser als
# MAX_ARG_STRLEN (128 KB) - "Argumentliste ist zu lang". Weder das Fenster noch
# README noch der Kopf von pull.sh duerfen sie empfehlen.
for _F in windows/START-RSYNC-SERVER.cmd README.md pull.sh; do
    if grep -q 'bash -c "\$(curl -fsSL' "$_Root/$_F"; then
        _Bad=ja
    else
        _Bad=nein
    fi
    t_assert_eq "nein" "$_Bad" "$_F empfiehlt nicht die bash -c \"\$(curl ...)\"-Form"
done

# Issue #6: ein ' oder ! im Ordnerpfad bricht die PowerShell-Literale bzw. die
# verzoegerte Erweiterung. Beide Skripte pruefen das VOR setlocal.
for _F in START-RSYNC-SERVER.cmd STOP-RSYNC-SERVER.cmd; do
    _Chk="$(awk '/findstr \/C:"!" \/C:"\x27"/ { f = NR } /^setlocal/ { s = NR } END { print (f > 0 && s > 0 && f < s) ? "ja" : "nein" }' "$_Root/windows/$_F")"
    t_assert_eq "ja" "$_Chk" "$_F: Pfadpruefung auf ! und ' steht vor setlocal"
    _Crlf="$(LC_ALL=C grep -c $'\r$' "$_Root/windows/$_F")"
    _Lines="$(wc -l < "$_Root/windows/$_F" | tr -d ' ')"
    t_assert_eq "$_Lines" "$_Crlf" "$_F: alle Zeilen mit CRLF"
done

# Einzeiler-Installation (install.ps1): laeuft per "irm | iex" - ein "exit"
# schloesse das Fenster des Anwenders, Nicht-ASCII kaeme verstuemmelt an.
_Ps="$_Root/windows/install.ps1"
[ -f "$_Ps" ] && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "windows/install.ps1 vorhanden"
LC_ALL=C grep -q '[^ -~[:space:]]' "$_Ps" && _Asc=nein || _Asc=ja
t_assert_eq "ja" "$_Asc" "install.ps1 ist reines ASCII"
grep -v '^\s*#' "$_Ps" | grep -qiw 'exit' && _Ex=ja || _Ex=nein
t_assert_eq "nein" "$_Ex" "install.ps1 benutzt kein exit (wuerde unter iex das Fenster schliessen)"
grep -q 'archive/refs/heads/main.zip' "$_Ps" && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "install.ps1 laedt das main-ZIP"
grep -q 'START-RSYNC-SERVER.cmd`" elevated' "$_Ps" && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "install.ps1 startet START mit 'elevated' (kein zweites UAC-Fenster)"
grep -q 'w2u add NAME --ip !_HintIp!' "$_Root/windows/START-RSYNC-SERVER.cmd" && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "START zeigt den fertigen w2u-add-Befehl"
grep -q "irm https://raw.githubusercontent.com/7onnie/win2unix/main/windows/install.ps1 | iex" "$_Root/README.md" && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "README nennt den Einzeiler"

t_summary
