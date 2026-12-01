#!/usr/bin/env bash
# Rechte im Ziel geradeziehen: Cygwin liefert zeitweise Ordner ohne
# Gruppenrechte (im Ernstfall 19 Ordner drwx------ neben 1248 drwxr-x---).
# Neue Eintraege bekommen per --chmod u+rwx/g+rx (Ordner) und u+rw/g+r
# (Dateien), vorhandene repariert w2u_fix_perms - vor und nach dem Transfer.
# Nie werden Rechte entfernt, "andere" bleibt unangetastet.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
. "$_Here/lib/daemon.sh"

_TmpRoot="$(mktemp -d)"
export TMPDIR="$_TmpRoot"
trap 'd_stop; chmod -R u+rwx "$_TmpRoot" 2>/dev/null; rm -rf "$_TmpRoot"' EXIT

W2U_LIB_ONLY=1 . "$_Root/pull.sh"

_mode() {
    if stat -c '%a' "$1" >/dev/null 2>&1; then
        stat -c '%a' "$1"
    else
        stat -f '%Lp' "$1"
    fi
}

# ---- Einheit: w2u_fix_perms ---------------------------------------------------
_T="$_TmpRoot/t"
mkdir -p "$_T/a/b" "$_T/c" "$_T/d" "$_T/e" "$_TmpRoot/draussen"
echo x > "$_T/a/f1"; echo x > "$_T/a/f2"; echo x > "$_T/a/f3"
chmod 600 "$_T/a/f1"; chmod 604 "$_T/a/f2"; chmod 755 "$_T/a/f3"
chmod 755 "$_T/c"; chmod 751 "$_T/d"; chmod 000 "$_T/e"
chmod 700 "$_T/a/b" "$_T/a"
chmod 700 "$_TmpRoot/draussen"
ln -s "$_TmpRoot/draussen" "$_T/link"
w2u_fix_perms "$_T"
t_assert_eq "750" "$(_mode "$_T/a")"   "Ordner 700 -> 750"
t_assert_eq "750" "$(_mode "$_T/a/b")" "Ordner 700 darunter -> 750 (Elternordner erst betretbar, dann rekursiv)"
t_assert_eq "750" "$(_mode "$_T/e")"   "Ordner 000 -> 750"
t_assert_eq "755" "$(_mode "$_T/c")"   "Ordner 755 bleibt 755"
t_assert_eq "751" "$(_mode "$_T/d")"   "Ordner 751 bleibt 751 (andere unangetastet)"
t_assert_eq "640" "$(_mode "$_T/a/f1")" "Datei 600 -> 640"
t_assert_eq "644" "$(_mode "$_T/a/f2")" "Datei 604 -> 644 (andere unangetastet)"
t_assert_eq "755" "$(_mode "$_T/a/f3")" "Datei 755 bleibt 755"
t_assert_eq "700" "$(_mode "$_TmpRoot/draussen")" "Symlink-Ziel ausserhalb wird nicht angefasst"

# ---- Argumente ------------------------------------------------------------------
_RsyncBin="$(command -v rsync)"
w2u_rsync_extra
case " ${_RsyncExtra[*]} " in
    *" --chmod=Du+rwx,Dg+rx,Fu+rw,Fg+r "*) _Has=ja ;;
    *) _Has=nein ;;
esac
t_assert_eq "ja" "$_Has" "Transfer-Argumente: --chmod=Du+rwx,Dg+rx,Fu+rw,Fg+r"

# ---- Ganzer Lauf ------------------------------------------------------------------
if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi
_Src="$_TmpRoot/src"
_I=1
while [ "$_I" -le 12 ]; do
    mkdir -p "$_Src/A/NAME/k$_I/sub"
    echo "x $_I" > "$_Src/A/NAME/k$_I/sub/t.txt"
    chmod 600 "$_Src/A/NAME/k$_I/sub/t.txt"
    chmod 700 "$_Src/A/NAME/k$_I/sub" "$_Src/A/NAME/k$_I"
    _I=$((_I + 1))
done
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi
_Z="$_TmpRoot/z"
mkdir -p "$_Z/NAME/k1/sub"
chmod 700 "$_Z/NAME/k1/sub" "$_Z/NAME/k1"
_Out="$(bash "$_Root/pull.sh" --jobs 2 "$D_Url/A/NAME" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "Lauf: rc 0"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "Lauf: PASS"
t_assert_eq "" "$(find "$_Z/NAME" -mindepth 1 -type d ! -perm -g=rx)" "kein Ordner ohne Gruppenrechte (neue und vorhandene)"
t_assert_eq "" "$(find "$_Z/NAME" -type f ! -perm -g=r)" "keine Datei ohne Gruppen-Leserecht"

t_summary
