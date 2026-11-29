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

# Issue #6: ein Pfad wie C:\Users\O'Brien\Mein Bundle & Co\$x darf nie in eine
# PowerShell-Kommandozeile eingesetzt werden (%~dp0 / %~f0 / %CD% in einer
# "powershell"-Zeile). Er geht ueber $env:W2U_DIR / $env:W2U_SELF. Das ist die
# Eigenschaft, die ', &, $, ` und Leerzeichen unschaedlich macht.
for _F in windows/START-RSYNC-SERVER.cmd windows/STOP-RSYNC-SERVER.cmd; do
    _Interp="$(grep -i 'powershell' "$_Root/$_F" | grep -v '^[[:space:]]*::' | grep -c '%~dp0\|%~f0\|%~d0\|%CD%\|%cd%')"
    t_assert_eq "0" "$_Interp" "$_F: kein Pfad (%~dp0/%~f0) in einer powershell-Zeile"
    _Env="$(grep -c '^set "W2U_DIR=%~dp0"$' "$_Root/$_F")"
    t_assert_eq "1" "$_Env" "$_F: W2U_DIR wird gesetzt"
    _Env="$(grep -c '^set "W2U_SELF=%~f0"$' "$_Root/$_F")"
    t_assert_eq "1" "$_Env" "$_F: W2U_SELF wird gesetzt"
    # Die Pruefung sperrt nur noch !, nicht mehr '
    _Guard="$(grep -c 'findstr /C:"!" /C:"'"'"'"' "$_Root/$_F")"
    t_assert_eq "0" "$_Guard" "$_F: der Ordnerpfad-Riegel sperrt kein ' mehr"
done

# Echter Test nur mit pwsh: die Kommandozeile der Aufgaben-XML (die haerteste
# Stelle: Escape, TrimEnd, -replace) laeuft gegen ein Verzeichnis, dessen Name
# ' & $ ` und Leerzeichen enthaelt. Ohne pwsh wird NICHT behauptet, es sei
# getestet - dann steht hier ein SKIP, und es bleibt der statische Test oben.
if command -v pwsh >/dev/null 2>&1; then
    _Tmp="$(mktemp -d)"
    _Dir="$_Tmp/O'Brien/Mein Bundle & Co/\$x\`y/"
    mkdir -p "$_Dir"
    printf '<W>@WORKDIR@</W>' > "$_Dir/rsyncd.task.template"
    _Line="$(grep -i 'powershell.*rsyncd.task.template' "$_Root/windows/START-RSYNC-SERVER.cmd")"
    _Body="${_Line#*-Command \"}"
    _Body="${_Body%\"}"
    W2U_DIR="$_Dir" pwsh -NoProfile -Command "$_Body" >/dev/null 2>&1
    t_assert_eq "ja" "$([ -f "$_Dir/w2u-task.xml" ] && echo ja || echo nein)" "pwsh: w2u-task.xml entsteht im Verzeichnis mit ' & \$ \` und Leerzeichen"
    rm -rf "$_Tmp"
else
    t_skip "pwsh nicht installiert - Ausfuehrungstest der PowerShell-Zeile uebersprungen (nur statisch geprueft)"
fi

t_summary
