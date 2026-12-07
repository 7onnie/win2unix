#!/usr/bin/env bash
# Issue #18: Restzeit nach Bytes statt nach fertigen Chunks, Messchunks der
# Auto-Messung hoechstens 1 GiB. Spec: docs/issue-18-eta-bytes.md, Abschnitt 10.
# 95 Chunks zu 18 GB zeigten "stockt" und 0/95, obwohl Bytes flossen; die
# Messrunden liefen stundenlang auf 18-GB-Chunks.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
. "$_Here/lib/daemon.sh"

_TmpRoot="$(mktemp -d)"
export TMPDIR="$_TmpRoot"
trap 'd_stop; rm -rf "$_TmpRoot"' EXIT

W2U_LIB_ONLY=1 . "$_Root/pull.sh"
_EtaWindow=3600
_EtaWarmup=600
_EtaFlatKb=1024
_EtaCutPct=5
_EtaSkipDiv=10
# Vor dem ersten Aufruf belegen: fehlt die Funktion noch (rot), soll set -u
# nicht vor t_summary abbrechen.
_Eta=""
_EtaBasis=""
_BytesOpen=""
_RateKbs=""
_DuBasis=""
_DuApp=""

# samples DATEI "t:kb" ... -> Zeilen "t kb app"
samples() {
    local _F="$1" _P
    shift
    : > "$_F"
    for _P in "$@"; do
        printf '%s %s %s\n' "${_P%%:*}" "${_P#*:}" "${_BasisCol:-app}" >> "$_F"
    done
}
_S="$_TmpRoot/du.samples"

# ---- w2u_byte_eta SAMPLES JETZT OFFEN_KB -> "zustand eta rate basis" ----------
samples "$_S" 0:0 300:300000 600:600000
t_assert_eq "ok 1200 1000 bytes" "$(w2u_byte_eta "$_S" 600 1200000 2>&1)" "S1: 1000 KB/s, 1,2 Mio KB offen -> 1200 s"
samples "$_S" 0:0 300:300000
t_assert_eq "warm - - bytes" "$(w2u_byte_eta "$_S" 300 1200000 2>&1)" "S2: Fenster erst 5 min -> warm"
samples "$_S" 0:0 300:0 600:0
t_assert_eq "flat - - bytes" "$(w2u_byte_eta "$_S" 600 1200000 2>&1)" "S3: keine Bytes ueber das Kurzfenster -> flat"
samples "$_S" 0:0 300:600000 600:1200000 900:1260000 1200:1320000
t_assert_eq "ok 600 200 bytes" "$(w2u_byte_eta "$_S" 1200 120000 2>&1)" "S5: langsamere Rate gilt (lang 1100, kurz 200)"
samples "$_S" 0:1000000 300:1300000 600:900000
t_assert_eq "warm - - bytes" "$(w2u_byte_eta "$_S" 600 1200000 2>&1)" "S8: KB faellt -> Fenster neu ab 600, warm"
samples "$_S" 0:0 300:300000 200:400000
t_assert_eq "warm - - bytes" "$(w2u_byte_eta "$_S" 300 1200000 2>&1)" "Uhr springt zurueck -> Fenster neu, warm"
samples "$_S" 0:0
t_assert_eq "none - - -" "$(w2u_byte_eta "$_S" 4000 1200000 2>&1)" "S9: letztes Sample aelter als das Fenster -> none"
t_assert_eq "none - - -" "$(w2u_byte_eta "$_TmpRoot/gibtsnicht" 4000 1200000 2>&1)" "keine Sampledatei -> none"
samples "$_S" 0:0 300:300000 600:600000
_Out="$(w2u_byte_eta "$_S" 600 0 2>&1)"
t_assert_eq "ok 0" "${_Out% * *}" "offen 0 -> Restzeit 0"
_BasisCol=bloecke samples "$_S" 0:0 300:300000 600:600000
t_assert_eq "ok 1200 1000 bytes-bloecke" "$(w2u_byte_eta "$_S" 600 1200000 2>&1)" "S13: du ohne scheinbare Groesse -> basis bytes-bloecke"
# Langfenster ueber 60 min: die aelteren Samples fallen heraus.
samples "$_S" 0:0 3000:100000 3600:700000 4200:1300000
t_assert_eq "ok 1000 1000 bytes" "$(w2u_byte_eta "$_S" 4200 1000000 2>&1)" "Langfenster: Sample aelter als 60 min zaehlt nicht"
# Kurzer Stillstand mitten drin: das Langfenster beginnt danach.
samples "$_S" 0:0 300:0 600:0 900:300000 1200:600000 1500:900000
t_assert_eq "ok 1000 1000 bytes" "$(w2u_byte_eta "$_S" 1500 1000000 2>&1)" "Stillstands-Schnitt: Rate erst ab dem letzten Stillstand"

# ---- w2u_open_bytes TABELLE ERGEBNIS -> "gesamt offen" -------------------------
_Tb="$_TmpRoot/chunks.bytes"
_Rs="$_TmpRoot/results"
printf 'chunk.b000001\t1073741824\nchunk.b000002\t1073741824\nchunk.b000003\t1073741824\n' > "$_Tb"
: > "$_Rs"
t_assert_eq "3221225472 3221225472" "$(w2u_open_bytes "$_Tb" "$_Rs" 2>&1)" "S4: 3 x 1 GiB, nichts fertig"
t_assert_eq "3221225472 3221225472" "$(w2u_open_bytes "$_Tb" "$_TmpRoot/keine" 2>&1)" "fehlende Ergebnisdatei: alles offen"
t_assert_eq "" "$(w2u_open_bytes "$_TmpRoot/keine" "$_Rs" 2>&1)" "fehlende Tabelle: leere Ausgabe"
printf 'chunk.b000001\t1000000000000\nchunk.b000002\t1000000000000\nchunk.b000003\t1000000000000\n' > "$_TmpRoot/gross.bytes"
printf 'chunk.b000002\t0\t1\n' > "$_TmpRoot/gross.res"
t_assert_eq "3000000000000 2000000000000" "$(w2u_open_bytes "$_TmpRoot/gross.bytes" "$_TmpRoot/gross.res" 2>&1)" "S11: Terabytes ohne 2^31-Kappung"
printf 'a\t100\nb\t200\nc\t300\n' > "$_TmpRoot/abc.bytes"
printf 'b\t0\t1\nb\t0\t1\nx\t0\t1\n' > "$_TmpRoot/abc.res"
t_assert_eq "600 400" "$(w2u_open_bytes "$_TmpRoot/abc.bytes" "$_TmpRoot/abc.res" 2>&1)" "S12: doppelte und fremde Ergebniszeilen"

# ---- w2u_eta_pick PHASE JETZT DONE TABELLE ERGEBNIS SAMPLES CHUNKS ------------
eta_reset() {
    _EtaKey=""
    _EtaT=()
    _EtaD=()
    _EtaHKey=""
    _EtaHT=()
    _EtaHO=()
    _Eta=""
    _EtaBasis=""
    _BytesOpen=""
    _RateKbs=""
}
# S4 (Abnahme #18): 0 fertige Chunks, Bytes wachsen -> Restzeit aus Bytes.
# Takt fuer Takt wie im Herzschlag: der Chunk-Zaehler steht 10 min auf 0 -
# frueher hiess das "stockt".
eta_reset
samples "$_S" 0:0
w2u_eta_pick parallel 0 0 "$_Tb" "$_Rs" "$_S" 3 > /dev/null 2>&1
samples "$_S" 0:0 300:153600
w2u_eta_pick parallel 300 0 "$_Tb" "$_Rs" "$_S" 3 > /dev/null 2>&1
samples "$_S" 0:0 300:153600 600:307200
w2u_eta_pick parallel 600 0 "$_Tb" "$_Rs" "$_S" 3 > /dev/null 2>&1
t_assert_eq "6144 bytes" "$_Eta $_EtaBasis" "S4: 0/3 Chunks, 512 KB/s, 3 GiB offen -> 6144 s nach Bytes"
t_assert_eq "3221225472 512" "$_BytesOpen $_RateKbs" "S4: bytes_open und rate_kbs"

# Tabelle fuer S6/S7: 100 Chunks zu 100 MiB, nichts fertig (10.240.000 KB offen).
_Tb100="$_TmpRoot/100.bytes"
awk 'BEGIN { for (i = 1; i <= 100; i++) printf "chunk.b%06d\t104857600\n", i }' > "$_Tb100"
# S6 Neustart: Bytes flach, aber Chunks rauschen durch -> "prueft".
eta_reset
_Pts=""
for _Step in 0:0 300:10 600:30 900:50; do
    _T="${_Step%%:*}"
    _Pts="$_Pts $_T:5000000"
    samples "$_S" $_Pts
    w2u_eta_pick parallel "$_T" "${_Step#*:}" "$_Tb100" "$_Rs" "$_S" 100 > /dev/null 2>&1
done
t_assert_eq "900|prueft" "$_Eta|$_EtaBasis" "S6: Neustart, Bytes flach, Chunks steigen -> prueft mit Chunk-Restzeit"
# S7: danach wachsen die Bytes wieder.
samples "$_S" $_Pts 1200:5300000
w2u_eta_pick parallel 1200 52 "$_Tb100" "$_Rs" "$_S" 100 > /dev/null 2>&1
t_assert_eq "1309|chunks" "$_Eta|$_EtaBasis" "S7: nach dem Stillstand erst warm (Schnitt bei 900) -> Chunk-Restzeit als Rueckfall"
samples "$_S" $_Pts 1200:5300000 1500:5600000
w2u_eta_pick parallel 1500 54 "$_Tb100" "$_Rs" "$_S" 100 > /dev/null 2>&1
t_assert_eq "10240|bytes|1000" "$_Eta|$_EtaBasis|$_RateKbs" "S7: Rate 1000 KB/s ab dem Stillstand, nicht stockt, nicht 0"
# S6b: Bytes flach UND Chunks stehen -> stockt.
eta_reset
_Pts=""
for _T in 0 300 600 900; do
    _Pts="$_Pts $_T:5000000"
    samples "$_S" $_Pts
    w2u_eta_pick parallel "$_T" 7 "$_Tb100" "$_Rs" "$_S" 100 > /dev/null 2>&1
done
t_assert_eq "stockt|bytes" "$_Eta|$_EtaBasis" "S6b: keine Bytes und kein Chunk ueber 10 min -> stockt"
# S9: kein frisches du-Sample -> Chunk-Restzeit wie bisher.
eta_reset
samples "$_S" 0:0
w2u_eta_pick parallel 3100 0 "$_Tb100" "$_Rs" "$_S" 100 > /dev/null 2>&1
w2u_eta_pick parallel 3700 10 "$_Tb100" "$_Rs" "$_S" 100 > /dev/null 2>&1
t_assert_eq "chunks" "$_EtaBasis" "S9: du-Sample veraltet -> eta_basis chunks"
t_assert_eq "5400" "$_Eta" "S9: Chunk-Restzeit (10 Chunks in 600 s, 90 offen)"
# Ohne Tabelle (Zeilen-Zerlegung): Chunk-Restzeit, auch wenn Bytes wachsen.
eta_reset
samples "$_S" 0:0 300:300000 600:600000
w2u_eta_pick parallel 0 0 "$_TmpRoot/keine.bytes" "$_Rs" "$_S" 100 > /dev/null 2>&1
w2u_eta_pick parallel 600 10 "$_TmpRoot/keine.bytes" "$_Rs" "$_S" 100 > /dev/null 2>&1
t_assert_eq "5400|chunks" "$_Eta|$_EtaBasis" "ohne Bytetabelle: Chunk-Restzeit (Rueckfall)"
# S10: alles fertig -> 0 nach Bytes, auch bei flachen Samples.
eta_reset
printf 'a\t100\n' > "$_TmpRoot/a.bytes"
printf 'a\t0\t1\n' > "$_TmpRoot/a.res"
samples "$_S" 0:500 300:500 600:500
w2u_eta_pick parallel 600 1 "$_TmpRoot/a.bytes" "$_TmpRoot/a.res" "$_S" 1 > /dev/null 2>&1
t_assert_eq "0|bytes|0" "$_Eta|$_EtaBasis|$_BytesOpen" "S10: alle Chunks fertig -> 0, basis bytes"
# Andere Phase: keine Restzeit.
eta_reset
samples "$_S" 0:0 300:300000 600:600000
w2u_eta_pick sweep 600 0 "$_Tb" "$_Rs" "$_S" 3 > /dev/null 2>&1
t_assert_eq "|" "$_Eta|$_EtaBasis" "Sweep: keine Restzeit, keine Basis"

# ---- S15: Bestand w2u_eta / w2u_eta_sample unveraendert -----------------------
t_assert_eq "600" "$(w2u_eta 0 0 600 10 20)" "S15: w2u_eta unveraendert"
eta_reset
w2u_eta_sample "parallel|100" 1000 10
w2u_eta_sample "parallel|100" 1600 22
t_assert_eq "3900" "$_Eta" "S15: w2u_eta_sample unveraendert"

# ---- Review-Funde #18 -----------------------------------------------------------
# R1: Rinnsal nach einem Neustart (geaenderte Dateien in sonst vorhandenen
# Chunks), danach 40 MB/s. Das Langfenster muss am Rinnsal schneiden, sonst
# zieht die Ueberspring-Rate die Restzeit eine Stunde lang auf das Vierfache.
_Pts=""
_K=5000000
for _T in 0 300 600 900 1200 1500 1800; do
    _Pts="$_Pts $_T:$_K"
    _K=$((_K + 2000))
done
_K=$((_K - 2000))
for _T in 2100 2400; do
    _K=$((_K + 12288000))
    _Pts="$_Pts $_T:$_K"
done
samples "$_S" $_Pts
t_assert_eq "ok 12800 40960 bytes" "$(w2u_byte_eta "$_S" 2400 524288000 2>&1)" "R1: Schnitt relativ zur Rate - Rinnsal zaehlt als Stillstand"
# R1b: Rinnsal, waehrend Chunks mit vielen Bytes fertig werden -> Neustart
# (prueft) mit Chunk-Restzeit, nicht "ok" mit ein paar KB/s (">99 Tage").
eta_reset
: > "$_TmpRoot/r1.res"
_Pts=""
_K=5000000
_D=0
for _T in 0 300 600 900 1200; do
    _Pts="$_Pts $_T:$_K"
    samples "$_S" $_Pts
    w2u_eta_pick parallel "$_T" "$_D" "$_Tb100" "$_TmpRoot/r1.res" "$_S" 100 > /dev/null 2>&1
    _N=0
    while [ "$_N" -lt 10 ]; do
        _D=$((_D + 1))
        printf 'chunk.b%06d\t0\t1\n' "$_D" >> "$_TmpRoot/r1.res"
        _N=$((_N + 1))
    done
    _K=$((_K + 2000))
done
t_assert_eq "1800|prueft" "$_Eta|$_EtaBasis" "R1b: Rinnsal, Chunks fertig -> prueft mit Chunk-Restzeit"
# R1d: danach sitzen die Worker auf grossen Chunks, keiner wird fertig, du
# hinkt nach (juengstes Sample bleibt 1200) - nie "stockt", Bytes kommen ja an.
for _T in 1500 1800 2100; do
    w2u_eta_pick parallel "$_T" "$_D" "$_Tb100" "$_TmpRoot/r1.res" "$_S" 100 > /dev/null 2>&1
    t_assert_eq "nein" "$([ "$_Eta" = "stockt" ] && echo ja || echo nein)" "R1d: Ueberspringen im du-Fenster, kein Chunk seit 10 min ($_T) -> kein stockt"
done
# R1e: echte Bytes ueber 10 min -> wieder Restzeit nach Bytes.
_K=5008000
for _T in 2400 2700 3000; do
    _K=$((_K + 3072000))
    _Pts="$_Pts $_T:$_K"
    samples "$_S" $_Pts
    w2u_eta_pick parallel "$_T" "$_D" "$_Tb100" "$_TmpRoot/r1.res" "$_S" 100 > /dev/null 2>&1
done
t_assert_eq "bytes" "$_EtaBasis" "R1e: nach dem Ueberspringen wachsen Bytes -> basis bytes"
_Num=ja
case "$_Eta" in
    ''|*[!0-9]*) _Num=nein ;;
esac
t_assert_eq "ja" "$_Num" "R1e: mit Zahl ($_Eta)"
# R1c: gesunder Lauf - 28 Messchunks zu 1 GiB rauschen schnell durch, die
# Bytes am Ziel wachsen mit. Bleibt "bytes", obwohl die Chunk-Restzeit viel
# kuerzer waere.
eta_reset
awk 'BEGIN { for (i = 1; i <= 28; i++) printf "chunk.b%06d\t1073741824\n", i
             for (i = 29; i <= 38; i++) printf "chunk.b%06d\t19327352832\n", i }' > "$_TmpRoot/r1c.bytes"
: > "$_TmpRoot/r1c.res"
_Pts=""
_D=0
for _T in 0 300 600; do
    _Pts="$_Pts $_T:$((_D * 1048576))"
    samples "$_S" $_Pts
    w2u_eta_pick parallel "$_T" "$_D" "$_TmpRoot/r1c.bytes" "$_TmpRoot/r1c.res" "$_S" 38 > /dev/null 2>&1
    _N=0
    while [ "$_N" -lt 14 ] && [ "$_D" -lt 28 ]; do
        _D=$((_D + 1))
        printf 'chunk.b%06d\t0\t1\n' "$_D" >> "$_TmpRoot/r1c.res"
        _N=$((_N + 1))
    done
done
t_assert_eq "3857|bytes" "$_Eta|$_EtaBasis" "R1c: Messchunks schnell, Bytes wachsen mit -> Restzeit nach Bytes"
# R2: warm, aber Chunks werden fertig -> Chunk-Restzeit als Rueckfall.
eta_reset
_D=0
for _T in 0 300 600 900; do
    if [ "$_T" -ge 600 ]; then
        samples "$_S" 600:0 900:153600
    else
        : > "$_S"
    fi
    w2u_eta_pick parallel "$_T" "$_D" "$_Tb100" "$_Rs" "$_S" 100 > /dev/null 2>&1
    _D=$((_D + 10))
done
t_assert_eq "2100|chunks" "$_Eta|$_EtaBasis" "R2: Bytemessung warm -> Chunk-Restzeit"
# R2b: warm, und der Chunk-Zaehler steht -> leer, NICHT "stockt" (das war #18).
eta_reset
for _T in 0 300 600 900; do
    if [ "$_T" -ge 600 ]; then
        samples "$_S" 600:0 900:153600
    else
        : > "$_S"
    fi
    w2u_eta_pick parallel "$_T" 0 "$_Tb100" "$_Rs" "$_S" 100 > /dev/null 2>&1
done
t_assert_eq "|bytes" "$_Eta|$_EtaBasis" "R2b: warm, 0 Chunks seit 10 min -> leer, kein stockt"
# R3: langsames du (Abstand 40 min). Das Fenster haengt am juengsten Sample,
# nicht an "jetzt" - sonst faellt das vorige heraus und es bleibt "warm".
samples "$_S" 0:0 2400:2400000
t_assert_eq "ok 1200 1000 bytes" "$(w2u_byte_eta "$_S" 4800 1200000 2>&1)" "R3: du alle 40 min -> trotzdem Restzeit"
samples "$_S" 0:0 2400:2400000
t_assert_eq "none - - -" "$(w2u_byte_eta "$_S" 6100 1200000 2>&1)" "R3: juengstes Sample aelter als 60 min -> none"
# R4: Phasenwechsel waehrend des Herzschlags - w2u_status mit Phasen-Sperre
# schreibt nichts, wenn die Phase inzwischen eine andere ist.
_StatusFile="$_TmpRoot/st_r4"
printf 'phase=parallel\nbytes_open=\n' > "$_StatusFile"
_StatusOnlyPhase=neu-zuerst w2u_status "bytes_open=0" "eta=0" > /dev/null 2>&1
_Rc=$?
t_assert_eq "1|" "$_Rc|$(sed -n 's/^bytes_open=//p' "$_StatusFile")" "R4: Phase gewechselt -> rc 1, bytes_open bleibt leer"
_StatusOnlyPhase=parallel w2u_status "bytes_open=5" > /dev/null 2>&1
t_assert_eq "0|5" "$?|$(sed -n 's/^bytes_open=//p' "$_StatusFile")" "R4: gleiche Phase -> geschrieben"
_StatusFile=""
_Hb="$(sed -n '/^w2u_heartbeat_start()/,/^}/p' "$_Root/pull.sh")"
t_assert_contains "$_Hb" '_StatusOnlyPhase="$_HbPhase"' "R4: Herzschlag schreibt nur in seine Phase"

# ---- S14: du misst scheinbare Groesse ------------------------------------------
mkdir -p "$_TmpRoot/app"
_I=1
while [ "$_I" -le 100 ]; do
    printf '123456789\n' > "$_TmpRoot/app/f$_I"
    _I=$((_I + 1))
done
_DstRoot="$_TmpRoot/app"
_WorkRoot=""
_DuApp=""
w2u_dst_kb_app > "$_TmpRoot/app.kb" 2>/dev/null
_App="$(cat "$_TmpRoot/app.kb")"
_Blk="$(w2u_dst_kb)"
[ -n "$_App" ] && [ -n "$_Blk" ] && [ "$_App" -lt "$_Blk" ] 2>/dev/null && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "S14: scheinbare Groesse ($_App KB) < Bloecke ($_Blk KB) bei 100 Kleinstdateien"
t_assert_eq "app" "$_DuBasis" "S14: _DuBasis=app"
_DstRoot="$_TmpRoot/gibtsnicht"
_DuApp=""
t_assert_eq "" "$(w2u_dst_kb_app 2>/dev/null)" "fehlendes Ziel: leere Ausgabe, keine 0"
# Erkennung der Schreibweise: Attrappen fuer GNU du (--apparent-size) und ein du,
# das keine der beiden kennt. Echtes GNU du gibt es auf diesem Mac nicht.
mkdir -p "$_TmpRoot/gnu" "$_TmpRoot/alt"
cat > "$_TmpRoot/gnu/du" <<'EOF'
#!/bin/bash
for _A in "$@"; do
    case "$_A" in
        -*A*) echo "du: invalid option -- 'A'" >&2; exit 1 ;;
        --apparent-size) _App=1 ;;
    esac
    _L="$_A"
done
[ -e "$_L" ] || exit 1
if [ -n "${_App:-}" ]; then printf '7\t%s\n' "$_L"; else printf '99\t%s\n' "$_L"; fi
EOF
cat > "$_TmpRoot/alt/du" <<'EOF'
#!/bin/bash
for _A in "$@"; do
    case "$_A" in
        --*) echo "du: unrecognized option" >&2; exit 64 ;;
        -*A*) echo "du: illegal option -- A" >&2; exit 64 ;;
    esac
    _L="$_A"
done
[ -e "$_L" ] || exit 1
printf '99\t%s\n' "$_L"
EOF
chmod +x "$_TmpRoot/gnu/du" "$_TmpRoot/alt/du"
_DstRoot="$_TmpRoot/app"
_SavePath="$PATH"
PATH="$_TmpRoot/gnu:$_SavePath"
_DuApp=""
_DuBasis=""
w2u_dst_kb_app > "$_TmpRoot/gnu.kb" 2>/dev/null
t_assert_eq "7 --apparent-size app" "$(cat "$_TmpRoot/gnu.kb") $_DuApp $_DuBasis" "GNU-Schreibweise --apparent-size erkannt"
PATH="$_TmpRoot/alt:$_SavePath"
_DuApp=""
_DuBasis=""
w2u_dst_kb_app > "$_TmpRoot/alt.kb" 2>/dev/null
t_assert_eq "99 none bloecke" "$(cat "$_TmpRoot/alt.kb") $_DuApp $_DuBasis" "du ohne scheinbare Groesse: Rueckfall Bloecke"
PATH="$_SavePath"
_DuApp=""
_DuBasis=""

# ---- Messchunks <= 1 GiB (w2u_chunk_bytes) ----------------------------------------
# mklisting DATEI ANZAHL_KLEIN: 100 Dateien zu 4 GiB in Gross/gNNN, dazu
# ANZAHL_KLEIN Ordner klein/kNNN mit je einer 64-MiB-Datei.
mklisting() {
    awk -v _K="$2" 'BEGIN {
        print "drwxrwx---              0 2026/11/27 19:03:04 ."
        print "drwxrwx---              0 2026/11/27 19:03:04 Gross"
        for (i = 1; i <= 100; i++) printf "-rwxr-x---  4.294.967.296 2026/11/27 19:03:04 Gross/g%03d\n", i
        print "drwxrwx---              0 2026/11/27 19:03:04 klein"
        for (i = 1; i <= _K; i++) {
            printf "drwxrwx---              0 2026/11/27 19:03:04 klein/k%03d\n", i
            printf "-rwxr-x---     67.108.864 2026/11/27 19:03:04 klein/k%03d/f.bin\n", i
        }
    }' > "$1"
    printf 'Gross\nklein\n' > "$1.work"
}
# chunkinfo LISTE N -> "bytes zeilen" des N-ten Chunks (aus chunks.bytes und Datei)
chunk_bytes_of() {
    awk -F '\t' -v _N="$2" 'NR == _N { print $2 }' "$1"
}
_SrcPrefix=""

# C2: 600 kleine Ordner, _PMax=8 -> 28 Messchunks zu je 16 Paketen = 1 GiB.
_TmpDir="$_TmpRoot/c2"
mkdir -p "$_TmpDir/chunks"
mklisting "$_TmpRoot/c2.listing" 600
_PMax=8
w2u_chunk_bytes "$_TmpRoot/c2.listing.work" "$_TmpRoot/c2.listing" "$_TmpDir/chunks" "$_TmpDir/chunks.list" > "$_TmpRoot/c2.out" 2>&1
t_assert_rc 0 "$?" "C2: w2u_chunk_bytes laeuft durch"
_Bad=""
_I=1
while [ "$_I" -le 28 ]; do
    _C="$(sed -n "${_I}p" "$_TmpDir/chunks.list")"
    _B="$(chunk_bytes_of "$_TmpDir/chunks.bytes" "$_I")"
    _L="$(grep -c . "$_C" 2>/dev/null)"
    _K="$(grep -c '^klein/k[0-9]*$' "$_C" 2>/dev/null)"
    if [ "$_B" != "1073741824" ] || [ "$_L" != "16" ] || [ "$_K" != "16" ]; then
        _Bad="$_Bad $_I:$_B/$_L/$_K"
    fi
    _I=$((_I + 1))
done
t_assert_eq "" "$_Bad" "C2: Chunks 1-28 je 16 kleine Pakete = 1073741824 Bytes"
_C29="$(sed -n 29p "$_TmpDir/chunks.list")"
_G="$(grep -c '^Gross/' "$_C29" 2>/dev/null)"
[ -n "$_G" ] && [ "$_G" -ge 1 ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "C2: ab Chunk 29 der Rest, groesste zuerst (4-GiB-Dateien)"
cat $(cat "$_TmpDir/chunks.list") > "$_TmpRoot/c2.alle" 2>/dev/null
t_assert_eq "700" "$(sort -u "$_TmpRoot/c2.alle" | grep -c .)" "C2: 700 Pakete (100 gross, 600 klein)"
t_assert_eq "0" "$(sort "$_TmpRoot/c2.alle" | uniq -d | wc -l | tr -d ' ')" "C2: kein Paket doppelt"
t_assert_eq "$(grep -c . "$_TmpDir/chunks.list")" "$(grep -c . "$_TmpDir/chunks.bytes" 2>/dev/null)" "C2: chunks.bytes hat eine Zeile je Chunk"
t_assert_eq "469762048000" "$(awk -F '\t' '{ s += $2 } END { printf "%.0f", s }' "$_TmpDir/chunks.bytes" 2>/dev/null)" "C2: Summe chunks.bytes = 437,5 GiB"
_Big="$(head -n 28 "$_TmpDir/chunks.list" | xargs grep -l '^Gross/' 2>/dev/null | wc -l | tr -d ' ')"
t_assert_eq "0" "$_Big" "C5: keine 4-GiB-Datei in einem Messchunk"
t_assert_contains "$(cat "$_TmpRoot/c2.out")" "28 Messchunks" "C2: Log nennt die Messchunks"

# C3: nur 100 kleine Ordner -> 7 Messchunks (6 x 1 GiB, 1 x 256 MiB) und Log.
_TmpDir="$_TmpRoot/c3"
mkdir -p "$_TmpDir/chunks"
mklisting "$_TmpRoot/c3.listing" 100
w2u_chunk_bytes "$_TmpRoot/c3.listing.work" "$_TmpRoot/c3.listing" "$_TmpDir/chunks" "$_TmpDir/chunks.list" > "$_TmpRoot/c3.out" 2>&1
_Seq=""
_I=1
while [ "$_I" -le 8 ]; do
    _Seq="$_Seq $(chunk_bytes_of "$_TmpDir/chunks.bytes" "$_I")"
    _I=$((_I + 1))
done
case "$_Seq" in
    " 1073741824 1073741824 1073741824 1073741824 1073741824 1073741824 268435456 "*) _Ok=ja ;;
    *) _Ok=nein ;;
esac
t_assert_eq "ja" "$_Ok" "C3: 7 Messchunks (6 x 1 GiB, 1 x 256 MiB), dann der Rest (bekam$_Seq)"
t_assert_contains "$(cat "$_TmpRoot/c3.out")" "nur 7 Messchunks" "C3: Log meldet zu wenige Messchunks"
t_assert_eq "436207616000" "$(awk -F '\t' '{ s += $2 } END { printf "%.0f", s }' "$_TmpDir/chunks.bytes" 2>/dev/null)" "C3: Summe chunks.bytes = Gesamt"

# C4: _PMax=4 -> 12 Messchunks.
_TmpDir="$_TmpRoot/c4"
mkdir -p "$_TmpDir/chunks"
_PMax=4
w2u_chunk_bytes "$_TmpRoot/c2.listing.work" "$_TmpRoot/c2.listing" "$_TmpDir/chunks" "$_TmpDir/chunks.list" > "$_TmpRoot/c4.out" 2>&1
_N1g="$(head -n 12 "$_TmpDir/chunks.bytes" 2>/dev/null | grep -c "	1073741824$")"
_B13="$(chunk_bytes_of "$_TmpDir/chunks.bytes" 13)"
[ "$_N1g" = "12" ] && [ -n "$_B13" ] && [ "$_B13" -gt 1073741824 ] 2>/dev/null && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "C4: _PMax=4 -> genau 12 Messchunks zu 1 GiB, Chunk 13 ist Rest ($_N1g, $_B13)"
_PMax=8

# Leere Tabelle bei rc 1: kein Listing -> keine chunks.bytes.
_TmpDir="$_TmpRoot/c6"
mkdir -p "$_TmpDir/chunks"
printf 'alt\t1\n' > "$_TmpDir/chunks.bytes"
: > "$_TmpRoot/leer.listing"
w2u_chunk_bytes "$_TmpRoot/c2.listing.work" "$_TmpRoot/leer.listing" "$_TmpDir/chunks" "$_TmpDir/chunks.list" > /dev/null 2>&1
[ -e "$_TmpDir/chunks.bytes" ] && _Has=ja || _Has=nein
t_assert_eq "nein" "$_Has" "rc 1 (kein Listing): keine alte chunks.bytes bleibt liegen"

# ---- neu-zuerst: Groessen durchreichen -------------------------------------------
cat > "$_TmpRoot/nf.listing" <<'L'
drwxr-xr-x          4,096 2026/11/26 17:56:46 .
-rw-r--r--      1.234.567 2026/11/25 09:00:00 a b/gross.doc
-rw-r--r--            100 2025/01/01 00:00:00 alt/x.txt
-rw-r--r--             10 2026/11/25 09:00:00 klein.txt
lrwxrwxrwx              5 2026/11/25 09:00:00 link -> klein.txt
-rw-r--r--          2.048 2026/11/26 09:00:00 c/d.txt
L
w2u_parse_newfiles "2026/11/01" "$_TmpRoot/nf.sizes" < "$_TmpRoot/nf.listing" > "$_TmpRoot/nf.sel"
t_assert_eq "a b/gross.doc|klein.txt|c/d.txt" "$(tr '\n' '|' < "$_TmpRoot/nf.sel" | sed 's/|$//')" "N1: Namen wie bisher"
t_assert_eq "1234567 10 2048" "$(tr '\n' ' ' < "$_TmpRoot/nf.sizes" 2>/dev/null | sed 's/ $//')" "N1: Groessen in derselben Reihenfolge, ohne Tausenderpunkte"
w2u_parse_newfiles "2026/11/01" < "$_TmpRoot/nf.listing" > "$_TmpRoot/nf.sel2"
t_assert_eq "$(cat "$_TmpRoot/nf.sel")" "$(cat "$_TmpRoot/nf.sel2")" "N2: ohne 2. Argument unveraendert"

mkdir -p "$_TmpRoot/nc"
printf 'a b/gross.doc\nklein.txt\n' > "$_TmpRoot/nc/chunk.aaaa"
printf 'c/d.txt\n' > "$_TmpRoot/nc/chunk.aaab"
printf '%s\n' "$_TmpRoot/nc/chunk.aaaa" "$_TmpRoot/nc/chunk.aaab" > "$_TmpRoot/nc.list"
w2u_chunk_sizes "$_TmpRoot/nc.list" "$_TmpRoot/nf.sizes" "$_TmpRoot/nc.bytes" > "$_TmpRoot/nc.sum" 2>/dev/null
t_assert_rc 0 "$?" "N3: w2u_chunk_sizes rc 0"
t_assert_eq "chunk.aaaa	1234577|chunk.aaab	2048" "$(tr '\n' '|' < "$_TmpRoot/nc.bytes" 2>/dev/null | sed 's/|$//')" "N3: Bytes je Scheibe in Listenreihenfolge"
t_assert_eq "1236625" "$(cat "$_TmpRoot/nc.sum")" "N3: Ausgabe ist die Summe"
printf '1234567\n10\n' > "$_TmpRoot/nf.kurz"
w2u_chunk_sizes "$_TmpRoot/nc.list" "$_TmpRoot/nf.kurz" "$_TmpRoot/nc2.bytes" > /dev/null 2>&1
_Rc=$?
[ -e "$_TmpRoot/nc2.bytes" ] && _Has=ja || _Has=nein
t_assert_eq "1 nein" "$_Rc $_Has" "N4: Groessendatei zu kurz -> rc 1, keine Ausgabedatei"

# ---- Integration: Lauf mit --neu-zuerst, Herzschlag und du-Takt -------------------
if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi
_Src="$_TmpRoot/src"
_I=1
while [ "$_I" -le 12 ]; do
    mkdir -p "$_Src/A/NAME/o$_I"
    dd if=/dev/zero of="$_Src/A/NAME/o$_I/f.bin" bs=1024 count=256 2>/dev/null
    _I=$((_I + 1))
done
if ! d_start "$_Src"; then
    t_skip "Daemon nicht startbar"
    t_summary
fi
# Langsames rsync fuer die Chunks: der Lauf dauert so einige Sekunden.
cat > "$_TmpRoot/slow" <<EOF
#!/bin/bash
case " \$* " in
    *" --files-from="*) sleep 1 ;;
esac
exec "$D_Bin" "\$@"
EOF
chmod +x "$_TmpRoot/slow"
_ZName="zielordner_eta18_$$"
_Z="$_TmpRoot/$_ZName"
mkdir -p "$_Z"
_St="$_TmpRoot/st"
_Tr="$_TmpRoot/trace"
_T0="$(date +%s)"
_Out="$(W2U_STATUS_TRACE="$_Tr" W2U_HEARTBEAT_SECS=1 W2U_DU_PAUSE=1 bash "$_Root/pull.sh" --rsync "$_TmpRoot/slow" --jobs 1 --neu-zuerst 3650 --status-file "$_St" "$D_Url/A/NAME" "$_Z" 2>&1)"
_Rc=$?
_Dur=$(( $(date +%s) - _T0 ))
t_assert_rc 0 "$_Rc" "Integration: rc 0"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "Integration: PASS"
[ "$_Dur" -lt 120 ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "Integration: kein Haenger am Ende (Dauer $_Dur s)"
# Trace der Schluessel: phase, bytes_total, eta_basis, kb_dst_at in Reihenfolge.
_Kv="$_Tr.kv"
_Bt="$(sed -n 's/^bytes_total=//p' "$_Kv" 2>/dev/null | grep -E '^[0-9]+$' | tail -n 1)"
[ -n "$_Bt" ] && [ "$_Bt" -gt 0 ] 2>/dev/null && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "Integration: bytes_total > 0 in der parallelen Phase (bekam ${_Bt:-leer})"
_N5="$(awk -F '=' '
    $1 == "phase" { ph = $2; next }
    $1 == "bytes_total" && $2 + 0 > 0 { seen[ph] = 1 }
    END { printf "%s %s", (("neu-zuerst" in seen) ? "neu" : "-"), (("parallel" in seen) ? "par" : "-") }
' "$_Kv" 2>/dev/null)"
t_assert_eq "neu par" "$_N5" "N5: bytes_total im Vorlauf gesetzt und bei phase=parallel neu gesetzt"
_Par="$(awk '$0 == "phase=parallel" { p = NR } p && NR > p && NR <= p + 3 && $0 == "bytes_open=" { print "leer"; exit }' "$_Kv" 2>/dev/null)"
t_assert_eq "leer" "$_Par" "phase=parallel leert bytes_open des Vorlaufs (sonst 100% bis zum naechsten Takt)"
_Bf="$(sed -n 's/^bytes_total=//p' "$_St" | tail -n 1)"
[ -n "$_Bf" ] && [ "$_Bf" -gt 0 ] 2>/dev/null && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "Integration: bytes_total > 0 nach PASS (bekam ${_Bf:-leer})"
_Basis="$(sed -n 's/^eta_basis=//p' "$_Kv" 2>/dev/null | grep -E '^(bytes|bytes-bloecke|prueft|chunks)$' | head -n 1)"
[ -n "$_Basis" ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "Integration: eta_basis hatte waehrend des Laufs einen Wert (${_Basis:-keiner})"
_At="$(sed -n 's/^kb_dst_at=//p' "$_Kv" 2>/dev/null | grep -E '^[0-9]+$' | head -n 1)"
[ -n "$_At" ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "Integration: kb_dst_at kam aus dem du-Takt (${_At:-nie})"
# Keine Waise: kein Prozess mehr, dessen argv das Ziel enthaelt (du traegt es).
# Zielname mit $$: kein fremder Prozess (etwa die aufrufende Shell) passt darauf.
_W=0
_Orph=1
while [ "$_W" -lt 10 ]; do
    ps -A -o args= > "$_TmpRoot/ps.txt" 2>/dev/null
    _Orph="$(grep -c "$_ZName" "$_TmpRoot/ps.txt")" || _Orph=0
    [ "$_Orph" -eq 0 ] && break
    sleep 0.5
    _W=$((_W + 1))
done
t_assert_eq "0" "$_Orph" "Integration: keine du-Waise nach dem Ende"

# ---- Keine du-Waise bei Abbruch mitten in einem langen du -----------------------
# Ein du, das am Ziel haengt (Millionen Dateien): Attrappe, die bei scheinbarer
# Groesse auf dem Testziel schlaeft und sonst das echte du ruft. Ihr argv traegt
# das Ziel - laeuft sie nach dem Ende noch, ist sie eine Waise.
_RealDu="$(command -v du)"
mkdir -p "$_TmpRoot/hangdu"
cat > "$_TmpRoot/hangdu/du" <<EOF
#!/bin/bash
_App=""
_Tgt=""
for _A in "\$@"; do
    case "\$_A" in
        --apparent-size|-A|-*A*) _App=1 ;;
    esac
    case "\$_A" in
        *zielordner_haenger*) _Tgt=1 ;;
    esac
done
if [ -n "\$_App" ] && [ -n "\$_Tgt" ]; then
    sleep 300
    exit 0
fi
exec "$_RealDu" "\$@"
EOF
chmod +x "$_TmpRoot/hangdu/du"
_HName="zielordner_haenger_$$"
_Z="$_TmpRoot/$_HName"
mkdir -p "$_Z"
PATH="$_TmpRoot/hangdu:$PATH" W2U_HEARTBEAT_SECS=1 W2U_DU_PAUSE=1 bash "$_Root/pull.sh" --rsync "$_TmpRoot/slow" --jobs 1 \
    --status-file "$_TmpRoot/st_h" "$D_Url/A/NAME" "$_Z" > "$_TmpRoot/out_h" 2>&1 &
_Pid=$!
_W=0
while kill -0 "$_Pid" 2>/dev/null && [ "$_W" -lt 120 ]; do
    if [ "$(sed -n 's/^phase=//p' "$_TmpRoot/st_h" 2>/dev/null | tail -n 1)" = "parallel" ]; then
        break
    fi
    sleep 0.5
    _W=$((_W + 1))
done
ps -A -o args= > "$_TmpRoot/ps_h1.txt" 2>/dev/null
_Hang="$(grep -c "hangdu/du .*$_HName" "$_TmpRoot/ps_h1.txt")" || _Hang=0
[ "$_Hang" -ge 1 ] && _Ok=ja || _Ok=nein
t_assert_eq "ja" "$_Ok" "Abbruch: das haengende du laeuft vor dem Signal (sonst prueft der Test nichts)"
kill -TERM "$_Pid" 2>/dev/null
wait "$_Pid" 2>/dev/null
_W=0
_Orph=1
while [ "$_W" -lt 10 ]; do
    ps -A -o args= > "$_TmpRoot/ps_h2.txt" 2>/dev/null
    _Orph="$(grep -c "$_HName" "$_TmpRoot/ps_h2.txt")" || _Orph=0
    [ "$_Orph" -eq 0 ] && break
    sleep 0.5
    _W=$((_W + 1))
done
t_assert_eq "0" "$_Orph" "Abbruch per TERM: kein du laeuft weiter"
pkill -f "$_HName" 2>/dev/null || true

t_summary
