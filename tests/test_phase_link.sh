#!/usr/bin/env bash
# Issues #15 und #16: der Phasen-Symlink <ziel>/NAME -> Zwischenordner.
#
# #16: --verify-only ist ein Lesepfad. Waehrend eines laufenden Auftrags (eigener
#      Link und/oder Sperre eines lebenden Laufs) bricht er mit rc 1 ab und
#      aendert nichts - auch keine Rechte durch den Link. Ist <ziel>/NAME ein
#      FREMDER Link, ist der Zustand nicht sicher bestimmbar: ebenfalls Abbruch.
# #15: wer durch den Link schreibt, erzeugt Dateien ohne Gegenstueck in der
#      Quelle (dauerhaft FAIL). Die Beweisregel bleibt unveraendert (Design-
#      Review offen); das Verhalten ist dokumentiert: der Lauf sagt beim Anlegen
#      des Links, dass im Ziel waehrend der Phase nichts zu aendern ist.
#
# Kein Daemon noetig: der Abbruch kommt im Preflight, vor jedem rsync-Aufruf.
# Alles unter mktemp -d.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"

_T="$(mktemp -d)"
_Pid=""
trap '[ -z "$_Pid" ] || kill "$_Pid" 2>/dev/null; chmod -R u+rwx "$_T" 2>/dev/null; rm -rf "$_T"' EXIT

_Src="rsync://10.0.0.1/e/Konv/Archiv"

# Baut <ziel> mit laufender Phase: Bestand im Zwischenordner, <ziel>/Archiv als
# eigener Link darauf. Im Bestand liegt ein Ordner ohne Eigentuemer-Rechte -
# genau den wuerde w2u_fix_perms (chmod u+rwx) durch den Link anfassen.
_Aufbau() {
    _Z="$_T/$1"
    mkdir -p "$_Z/.w2u-stage-Archiv/Konv/Archiv/gesperrt"
    echo x > "$_Z/.w2u-stage-Archiv/Konv/Archiv/gesperrt/f.txt"
    chmod 500 "$_Z/.w2u-stage-Archiv/Konv/Archiv/gesperrt"
    ln -s ".w2u-stage-Archiv/Konv/Archiv" "$_Z/Archiv"
}
_Modus() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# --- #16 a) eigener Link, keine Sperre ------------------------------------
_Aufbau a
_Out="$(bash "$_Root/pull.sh" --verify-only --log-dir "$_T/log-a" "$_Src" "$_T/a" 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "#16 --verify-only mit eigenem Phasen-Link: rc 1"
t_assert_contains "$_Out" "Auftrag laeuft noch" "#16 Meldung nennt den laufenden Auftrag"
t_assert_eq "500" "$(_Modus "$_T/a/.w2u-stage-Archiv/Konv/Archiv/gesperrt")" "#16 Rechte im Zwischenordner unveraendert (kein chmod durch den Link)"

# --- #16 b) Sperre eines lebenden pull-Laufs, Ziel ein echtes Verzeichnis ---
mkdir -p "$_T/b/Archiv/gesperrt"
chmod 500 "$_T/b/Archiv/gesperrt"
mkdir "$_T/b/.w2u-stage-Archiv.lock"
bash -c 'sleep 60; : pull.sh' &
_Pid=$!
printf '%s\n' "$_Pid" > "$_T/b/.w2u-stage-Archiv.lock/pid"
_Out="$(bash "$_Root/pull.sh" --verify-only --log-dir "$_T/log-b" "$_Src" "$_T/b" 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "#16 --verify-only bei Sperre eines lebenden Laufs: rc 1"
t_assert_contains "$_Out" "$_Pid" "#16 Meldung nennt die PID des laufenden Auftrags"
t_assert_eq "500" "$(_Modus "$_T/b/Archiv/gesperrt")" "#16 Rechte bei Sperre unveraendert"
kill "$_Pid" 2>/dev/null; _Pid=""

# --- #16 c) fremder Link: fail-closed, kein chmod hindurch -------------------
mkdir -p "$_T/c/echt/gesperrt"
chmod 500 "$_T/c/echt/gesperrt"
ln -s echt "$_T/c/Archiv"
_Out="$(bash "$_Root/pull.sh" --verify-only --log-dir "$_T/log-c" "$_Src" "$_T/c" 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "#16 --verify-only mit fremdem Symlink: rc 1 (fail-closed)"
t_assert_contains "$_Out" "nicht der Link dieses Werkzeugs" "#16 Meldung benennt den fremden Link als Grund"
t_assert_eq "500" "$(_Modus "$_T/c/echt/gesperrt")" "#16 Rechte durch fremden Link unveraendert"

# --- #16 d) w2u_fix_perms selbst folgt keinem Link ---------------------------
W2U_LIB_ONLY=1 . "$_Root/pull.sh"
_Aufbau d
_VerifyOnly=1
w2u_fix_perms "$_T/d/Archiv"
t_assert_eq "500" "$(_Modus "$_T/d/.w2u-stage-Archiv/Konv/Archiv/gesperrt")" "#16 w2u_fix_perms im Pruefmodus ueber einen Symlink aendert nichts"
_VerifyOnly=0; _DstRoot="$_T/d/Archiv"; _StageLink=".w2u-stage-Archiv/Konv/Archiv"
w2u_fix_perms "$_T/d/Archiv"
t_assert_eq "500" "$(_Modus "$_T/d/.w2u-stage-Archiv/Konv/Archiv/gesperrt")" "#16 w2u_fix_perms ueber den eigenen Phasen-Link aendert nichts"
mkdir -p "$_T/d2/gesperrt"; chmod 500 "$_T/d2/gesperrt"
w2u_fix_perms "$_T/d2"
t_assert_eq "750" "$(_Modus "$_T/d2/gesperrt")" "w2u_fix_perms repariert weiterhin in einem echten Verzeichnis (u+rwx,g+rx seit 0.3.7)"

# --- #15 dokumentiertes Verhalten beim Anlegen des Links ---------------------
_DstDir="$_T/e"; _DstRoot="$_T/e/Archiv"; _StageDir="$_T/e/.w2u-stage-Archiv"
_StageLeaf="$_StageDir/Konv/Archiv"; _StageLink=".w2u-stage-Archiv/Konv/Archiv"
mkdir -p "$_DstRoot"; echo y > "$_DstRoot/f"
_Out="$(w2u_stage_in 2>&1)"
t_assert_contains "$_Out" "nichts im Ziel aendern" "#15 Link-Meldung sagt: waehrend der Phase nichts im Ziel aendern"
t_assert_eq "1" "$([ -L "$_DstRoot" ] && echo 1 || echo 0)" "#15 Link wird weiterhin angelegt"

t_summary
