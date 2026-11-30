#!/usr/bin/env bash
# Issue #5: die Zerlegung beachtet --exclude-from. Vorher stieg sie in
# ausgeschlossene Ordner hinab - ein unlesbarer Altbestand, der ohnehin
# ausgeschlossen ist, beendete dann den ganzen Lauf.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
. "$_Here/lib/daemon.sh"

if [ "$(id -u)" -eq 0 ]; then
    t_skip "laeuft als root - Rechte wirken nicht"
    t_summary
fi

_TmpRoot="$(mktemp -d)"
export TMPDIR="$_TmpRoot"
trap 'd_stop; chmod -R u+rwx "$_TmpRoot" 2>/dev/null; rm -rf "$_TmpRoot"' EXIT

# ---- Einheit: welche Muster filtern die Zerlegung? ---------------------------
W2U_LIB_ONLY=1 . "$_Root/pull.sh"
_Ex="$_TmpRoot/ex"
x_names() {
    w2u_decomp_excl_load "$_Ex"
    local _N _Out=""
    for _N in Alt alt Thumbs.db a.tmp Bilder Neu; do
        if w2u_decomp_excluded "$_N" d "${1:-0}"; then
            _Out="$_Out$_N "
        fi
    done
    printf '%s' "${_Out% }"
}
printf '%s\n' '# Kommentar' '' 'Alt' '- *.tmp' 'Thumbs.db' > "$_Ex"
t_assert_eq "Alt Thumbs.db a.tmp" "$(x_names)" "einfache Muster: Name, '- '-Regel, Glob"
printf '%s\n' '+ Neu' '- *' > "$_Ex"
t_assert_eq "Alt alt Thumbs.db a.tmp Bilder" "$(x_names)" "Einschluss vor '- *': erste passende Regel gewinnt"
printf '%s\n' 'Alt' '!' 'Bilder' > "$_Ex"
t_assert_eq "Bilder" "$(x_names)" "'!' leert die Liste davor"
printf '%s\n' 'Alt' '-! Neu' 'Bilder' > "$_Ex"
t_assert_eq "Alt" "$(x_names)" "Regel mit Modifikator: danach wird nichts mehr ausgeschlossen"
printf '%s\n' 'A\*t' 'Alt' > "$_Ex"
t_assert_eq "" "$(x_names)" "Backslash-Muster zuerst: nichts ausgeschlossen"
printf '%s\n' 'Alt' 'X/Alt' 'Bilder' > "$_Ex"
t_assert_eq "Alt" "$(x_names)" "Muster mit Schraegstrich: dahinter wird nichts mehr ausgeschlossen"
printf '%s\n' '/Bilder' 'Alt' > "$_Ex"
t_assert_eq "Alt" "$(x_names 0)" "verankertes '/Bilder' trifft tiefer nicht"
t_assert_eq "Alt Bilder" "$(x_names 1)" "verankertes '/Bilder' trifft auf der obersten Ebene"
printf '%s\n' '+ a**b' 'Alt' > "$_Ex"
t_assert_eq "" "$(x_names)" "'**' vergleicht rsync mit dem ganzen Pfad: dahinter nichts ausgeschlossen"
printf '%s\r\n' 'Alt' > "$_Ex"
t_assert_eq "Alt" "$(x_names)" "CRLF-Zeilenende"
printf '%s\n' 'Bilder/' > "$_Ex"
w2u_decomp_excl_load "$_Ex"
w2u_decomp_excluded Bilder d 0 && _D=ja || _D=nein
w2u_decomp_excluded Bilder f 0 && _F=ja || _F=nein
t_assert_eq "ja nein" "$_D $_F" "'Bilder/' trifft nur Ordner"

# ---- Ganzer Lauf: ausgeschlossener, unlesbarer Ordner -------------------------
if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi
_Src="$_TmpRoot/src"
_I=1
while [ "$_I" -le 6 ]; do
    mkdir -p "$_Src/A/NAME/$_I/sub"
    echo "datei $_I" > "$_Src/A/NAME/$_I/sub/f.txt"
    _I=$((_I + 1))
done
mkdir -p "$_Src/A/NAME/3/Alt/tief"
echo alt > "$_Src/A/NAME/3/Alt/tief/x.txt"
echo weg > "$_Src/A/NAME/2/sub/b.tmp"
chmod 000 "$_Src/A/NAME/3/Alt"
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi
printf '%s\n' 'Alt' '*.tmp' > "$_TmpRoot/excl"
_Z="$_TmpRoot/z"
mkdir -p "$_Z"
_Out="$(bash "$_Root/pull.sh" --jobs 2 --exclude-from "$_TmpRoot/excl" "$D_Url/A/NAME" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "ausgeschlossener unlesbarer Ordner: Lauf endet mit rc 0"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "und PASS"
t_assert_eq "6" "$(find "$_Z/NAME" -name f.txt | wc -l | tr -d ' ')" "alle 6 uebrigen Dateien am Ziel"
[ -e "$_Z/NAME/3/Alt" ] && _Has=ja || _Has=nein
t_assert_eq "nein" "$_Has" "Alt nicht am Ziel"
[ -e "$_Z/NAME/2/sub/b.tmp" ] && _Has=ja || _Has=nein
t_assert_eq "nein" "$_Has" "*.tmp nicht am Ziel"
chmod 755 "$_Src/A/NAME/3/Alt"

t_summary
