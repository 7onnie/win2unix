#!/usr/bin/env bash
# --name (Zielname, fuer die Inhalt-Form in w2u) und --anlegen (fehlende
# Zielordner anlegen). Echte Laeufe gegen einen echten Daemon.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
. "$_Here/lib/daemon.sh"

_TmpRoot="$(mktemp -d)"
export TMPDIR="$_TmpRoot"
trap 'd_stop; rm -rf "$_TmpRoot"' EXIT

# ---- Parsen: ungueltige Namen und Kombinationen -> Exit 3 -------------------
_Out="$(bash "$_Root/pull.sh" --name "a/b" "rsync://10.0.0.1/e/X/Bilder" "$_TmpRoot" 2>&1)"; _Rc=$?
t_assert_rc 3 "$_Rc" "--name mit Schraegstrich: Exit 3"
_Out="$(bash "$_Root/pull.sh" --name ".." "rsync://10.0.0.1/e/X/Bilder" "$_TmpRoot" 2>&1)"; _Rc=$?
t_assert_rc 3 "$_Rc" "--name '..': Exit 3"
_Out="$(bash "$_Root/pull.sh" --name "BRIEFE" "rsync://10.0.0.1/e/X/Bilder/" "$_TmpRoot" 2>&1)"; _Rc=$?
t_assert_rc 3 "$_Rc" "--name mit Schraegstrich-Quelle: Exit 3"

if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi
_Src="$_TmpRoot/src"
_SrcB="$_Src/Konv/Albis/Bilder"
_I=1
while [ "$_I" -le 15 ]; do
    mkdir -p "$_SrcB/$_I"
    echo "bild $_I" > "$_SrcB/$_I/$_I.jpg"
    _I=$((_I + 1))
done
echo direkt > "$_SrcB/direkt.txt"
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi
_Url="$D_Url/Konv/Albis/Bilder"

# ---- 1: Inhalt von Bilder nach <z>/BRIEFE, parallel ---------------------------
_Z="$_TmpRoot/z1"
mkdir -p "$_Z"
_Out="$(bash "$_Root/pull.sh" --jobs 4 --name BRIEFE "$_Url" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "--name: rc 0"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "--name: PASS"
t_assert_contains "$_Out" "parallele Phase:" "--name: parallel"
t_assert_eq "" "$(diff -r "$_SrcB" "$_Z/BRIEFE" 2>&1)" "--name: <z>/BRIEFE = Inhalt von Bilder"
t_assert_eq "BRIEFE" "$(ls -A "$_Z" | tr '\n' ' ' | sed 's/ $//')" "--name: unter <z> liegt nur BRIEFE"

# Wiederholung: No-op mit PASS.
_Out="$(bash "$_Root/pull.sh" --jobs 4 --name BRIEFE "$_Url" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "--name Wiederholung: rc 0"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "--name Wiederholung: PASS"

# ---- 2: Absturz mitten in der Phase, Fortsetzen ---------------------------------
_Z="$_TmpRoot/z2"
_Leaf="$_Z/.w2u-stage-BRIEFE/Konv/Albis/Bilder"
mkdir -p "$_Leaf/1"
cp -p "$_SrcB/1/1.jpg" "$_Leaf/1/"
ln -s ".w2u-stage-BRIEFE/Konv/Albis/Bilder" "$_Z/BRIEFE"
_Out="$(bash "$_Root/pull.sh" --jobs 4 --name BRIEFE "$_Url" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "--name nach Absturz: rc 0"
t_assert_eq "" "$(diff -r "$_SrcB" "$_Z/BRIEFE" 2>&1)" "--name nach Absturz: vollstaendig"
t_assert_eq "BRIEFE" "$(ls -A "$_Z" | tr '\n' ' ' | sed 's/ $//')" "--name nach Absturz: kein Zwischenordner uebrig"

# ---- 3: --anlegen ------------------------------------------------------------------
_Z="$_TmpRoot/z3/neu/tief"
_Out="$(bash "$_Root/pull.sh" --jobs 4 "$_Url" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "ohne --anlegen: fehlendes Zielverzeichnis ist ein Abbruch"
[ -e "$_TmpRoot/z3" ] && _Has=ja || _Has=nein
t_assert_eq "nein" "$_Has" "ohne --anlegen: nichts angelegt"
_Out="$(bash "$_Root/pull.sh" --jobs 4 --anlegen --name BRIEFE "$_Url" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "--anlegen: rc 0"
t_assert_eq "" "$(diff -r "$_SrcB" "$_Z/BRIEFE" 2>&1)" "--anlegen: Ordnerkette angelegt, Inhalt vollstaendig"
_Z="$_TmpRoot/z4/x"
_Out="$(bash "$_Root/pull.sh" --dry-run --anlegen "$_Url" "$_Z" 2>&1)"; _Rc=$?
[ -e "$_TmpRoot/z4" ] && _Has=ja || _Has=nein
t_assert_eq "nein" "$_Has" "--anlegen im Trockenlauf legt nichts an"

t_summary
