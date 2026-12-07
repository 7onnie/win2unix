#!/usr/bin/env bash
# Issue #17: Zerlegung nach Bytes. Wenige riesige Ordner ergaben 29 Chunks zu je
# 4 Ordnern - am Ende lief eine Stunde lang ein einziger rsync. Mit dem Listing
# des Vorlaufs (Groessen aller Dateien) werden grosse Pakete weiter zerlegt und
# die Chunks nach Bytes gepackt, groesste zuerst.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
. "$_Here/lib/daemon.sh"

_TmpRoot="$(mktemp -d)"
export TMPDIR="$_TmpRoot"
trap 'd_stop; rm -rf "$_TmpRoot"' EXIT

W2U_LIB_ONLY=1 . "$_Root/pull.sh"

# ---- Einheit: synthetisches Listing --------------------------------------------
# Riesig/ hat 3 Unterordner zu je 10 x 100 MB, dazu 40 kleine Ordner zu je 1 MB.
# Format wie "rsync -r --list-only": Typ+Rechte, Groesse mit Tausenderpunkten,
# Datum, Zeit, Name (mit Leerzeichen moeglich), Symlinks mit " -> Ziel".
_L="$_TmpRoot/listing"
{
    printf 'drwxrwx---              0 2026/11/27 19:03:04 .\n'
    printf 'drwxrwx---              0 2026/11/27 19:03:04 Riesig\n'
    for _A in a b c; do
        printf 'drwxrwx---              0 2026/11/27 19:03:04 Riesig/%s\n' "$_A"
        _I=1
        while [ "$_I" -le 10 ]; do
            printf -- '-rwxr-x---    104.857.600 2026/11/27 19:03:04 Riesig/%s/bild %s.dcm\n' "$_A" "$_I"
            _I=$((_I + 1))
        done
    done
    printf 'drwxrwx---              0 2026/11/27 19:03:04 Riesig/leer\n'
    printf 'lrwxrwxrwx             10 2026/11/27 19:03:04 Riesig/link -> a/bild 1.dcm\n'
    _I=1
    while [ "$_I" -le 40 ]; do
        printf 'drwxrwx---              0 2026/11/27 19:03:04 klein%02d\n' "$_I"
        printf -- '-rwxr-x---      1.048.576 2026/11/27 19:03:04 klein%02d/f.txt\n' "$_I"
        _I=$((_I + 1))
    done
    printf -- '-rwxr-x---          2.048 2026/11/27 19:03:04 wurzel.txt\n'
} > "$_L"
# Arbeitspakete aus der Zerlegung (relativ zur Quelle). "fehlt" steht nicht im
# Listing (seither entstanden) und muss trotzdem in einem Chunk landen.
{
    echo Riesig
    _I=1
    while [ "$_I" -le 40 ]; do
        printf 'klein%02d\n' "$_I"
        _I=$((_I + 1))
    done
    echo wurzel.txt
    echo fehlt
} > "$_TmpRoot/work"
_TmpDir="$_TmpRoot/t1"
mkdir -p "$_TmpDir/chunks"
_PMax=8
_SrcPrefix="j/A/NAME"
w2u_chunk_bytes "$_TmpRoot/work" "$_L" "$_TmpDir/chunks" "$_TmpDir/chunks.list" > "$_TmpRoot/out1" 2>&1
_Rc=$?
t_assert_rc 0 "$_Rc" "w2u_chunk_bytes laeuft durch"
t_assert_eq "$_TmpDir/chunks.list" "$_ChunkListFile" "Chunkliste ist fuer den Bericht registriert"
cat $(cat "$_TmpDir/chunks.list") > "$_TmpRoot/alle"
t_assert_eq "0" "$(grep -vc '^j/A/NAME/' "$_TmpRoot/alle")" "jede Zeile traegt den modul-relativen Praefix"
sed 's|^j/A/NAME/||' "$_TmpRoot/alle" | sort > "$_TmpRoot/pakete"
grep -qx 'Riesig' "$_TmpRoot/pakete" && _Has=ja || _Has=nein
t_assert_eq "nein" "$_Has" "der riesige Ordner ist kein einzelnes Paket mehr"
grep -qx 'Riesig/a' "$_TmpRoot/pakete" && _Has=ja || _Has=nein
t_assert_eq "nein" "$_Has" "auch Riesig/a (1 GB) wird weiter zerlegt"
grep -qx 'Riesig/a/bild 3.dcm' "$_TmpRoot/pakete" && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "einzelne grosse Dateien werden eigene Pakete (mit Leerzeichen im Namen)"
grep -qx 'Riesig/leer' "$_TmpRoot/pakete" && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "leerer Unterordner eines zerlegten Ordners bleibt als Paket erhalten"
grep -qx 'Riesig/link' "$_TmpRoot/pakete" && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "Symlink wird mit seinem Namen (ohne ' -> Ziel') Paket"
grep -qx 'fehlt' "$_TmpRoot/pakete" && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "Arbeitspaket ohne Listing-Eintrag geht nicht verloren"
grep -qx 'klein07' "$_TmpRoot/pakete" && _Has=ja || _Has=nein
t_assert_eq "ja" "$_Has" "kleine Ordner bleiben ganze Pakete"
t_assert_eq "0" "$(sort "$_TmpRoot/pakete" | uniq -d | wc -l | tr -d ' ')" "kein Paket doppelt"
# Abdeckung: jede Datei des Listings liegt unter genau einem Paket.
_Unc="$(awk -v _P="$_TmpRoot/pakete" '
    BEGIN { while ((getline _L < _P) > 0) pk[_L] = 1 }
    substr($1, 1, 1) != "-" { next }
    {
        n = $0; sub(/^[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ /, "", n)
        c = 0; q = n
        while (1) { if (q in pk) c++; i = match(q, /\/[^\/]*$/); if (!i) break; q = substr(q, 1, i - 1) }
        if (c != 1) { print n " (" c ")" }
    }' "$_L")"
t_assert_eq "" "$_Unc" "jede Datei liegt unter genau einem Paket"
# Groesste zuerst: der erste Chunk enthaelt eine 100-MB-Datei, nicht kleinXX.
_First="$(head -n 1 "$(head -n 1 "$_TmpDir/chunks.list")")"
case "$_First" in
    j/A/NAME/Riesig/*) _Ok=ja ;;
    *) _Ok=nein ;;
esac
t_assert_eq "ja" "$_Ok" "groesste Pakete stehen im ersten Chunk (bekam $_First)"
_N="$(grep -c . "$_TmpDir/chunks.list")"
[ "$_N" -ge 30 ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "genug Chunks fuer gleichmaessige Last (bekam $_N, vorher 4*P=32 nach Zeilen, aber ungleich)"
# Kein Chunk viel groesser als ein Zielwert (Gesamt/128 = ~25 MB) - ausser er
# besteht aus EINER Datei, die sich nicht teilen laesst.
_Big="$(while read -r _C; do
    _Lines="$(grep -c . "$_C")"
    [ "$_Lines" -gt 1 ] || continue
    grep -c 'Riesig/.*/bild' "$_C" | awk '$1 > 1'
done < "$_TmpDir/chunks.list")"
t_assert_eq "" "$_Big" "kein Chunk mit mehreren 100-MB-Dateien"
# Issue #18 (C1): Bytetabelle fuer die Restzeit, eine Zeile je Chunk, Summe =
# Gesamt aus dem Listing (30 x 100 MiB + 40 x 1 MiB + 2 KB).
t_assert_eq "$_N" "$(grep -c . "$_TmpDir/chunks.bytes" 2>/dev/null)" "C1: chunks.bytes hat eine Zeile je Chunk"
t_assert_eq "3187673088" "$(awk -F '\t' '{ s += $2 } END { printf "%.0f", s }' "$_TmpDir/chunks.bytes" 2>/dev/null)" "C1: Summe chunks.bytes = Gesamt aus dem Listing"
_First="$(head -n 1 "$_TmpDir/chunks.bytes" 2>/dev/null | cut -f 1)"
t_assert_eq "$(basename "$(head -n 1 "$_TmpDir/chunks.list")")" "$_First" "C1: Spalte 1 ist der Chunkname wie in der Ergebnisdatei"

# Ohne brauchbares Listing (leer): Fallback-Signal rc 1, nichts registriert.
_TmpDir="$_TmpRoot/t2"
mkdir -p "$_TmpDir/chunks"
_ChunkListFile=""
: > "$_TmpRoot/leer.listing"
w2u_chunk_bytes "$_TmpRoot/work" "$_TmpRoot/leer.listing" "$_TmpDir/chunks" "$_TmpDir/chunks.list" > /dev/null 2>&1
_Rc=$?
t_assert_rc 1 "$_Rc" "leeres Listing: rc 1 (Aufrufer nimmt die Zeilen-Zerlegung)"
t_assert_eq "" "$_ChunkListFile" "leeres Listing: keine Chunkliste registriert"

# ---- Ganzer Lauf ------------------------------------------------------------------
if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi
_Src="$_TmpRoot/src"
mkdir -p "$_Src/A/NAME/Riesig/a" "$_Src/A/NAME/Riesig/b"
_I=1
while [ "$_I" -le 6 ]; do
    dd if=/dev/zero of="$_Src/A/NAME/Riesig/a/f$_I.bin" bs=1024 count=512 2>/dev/null
    dd if=/dev/zero of="$_Src/A/NAME/Riesig/b/g$_I.bin" bs=1024 count=512 2>/dev/null
    _I=$((_I + 1))
done
_I=1
while [ "$_I" -le 12 ]; do
    mkdir -p "$_Src/A/NAME/k$_I"
    echo "klein $_I" > "$_Src/A/NAME/k$_I/t.txt"
    _I=$((_I + 1))
done
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi
_Z="$_TmpRoot/z"
mkdir -p "$_Z"
_Out="$(bash "$_Root/pull.sh" --jobs 2 --neu-zuerst 30 "$D_Url/A/NAME" "$_Z" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "Lauf mit Byte-Zerlegung: rc 0"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "Lauf mit Byte-Zerlegung: PASS"
t_assert_contains "$_Out" "nach Bytes" "die Byte-Zerlegung wird angesagt"
t_assert_eq "" "$(diff -r "$_Src/A/NAME" "$_Z/NAME" 2>&1)" "inhaltlich identisch"
mkdir -p "$_TmpRoot/z2"
_Out="$(bash "$_Root/pull.sh" --jobs 2 "$D_Url/A/NAME" "$_TmpRoot/z2" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "ohne --neu-zuerst (kein Listing): wie bisher, rc 0"
case "$_Out" in
    *"nach Bytes"*) _Has=ja ;;
    *) _Has=nein ;;
esac
t_assert_eq "nein" "$_Has" "ohne Listing keine Byte-Zerlegung"

t_summary
