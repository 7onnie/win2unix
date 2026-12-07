#!/usr/bin/env bash
#
# #22: Zeitstempel ausserhalb des ext4-Bereichs (1899, 1900, 7600).
#
# Das Ziel klemmt solche mtimes auf -2^31 bzw. 15032385535; der Verify sah
# danach ">f..t......" und endete bei jedem Lauf mit FAIL. Entschuldigt werden
# darf NUR ein reiner Zeitstempel-Befund, dessen Ziel-mtime exakt auf der
# Klemmgrenze liegt, dessen Quellwert jenseits der Grenze liegt UND dessen
# Inhalt per Pruefsumme gleich ist. Alles andere bleibt FAIL (fail-closed).
#
# Laeuft ohne daemon-faehiges rsync: ein Stub liefert die Itemize-Zeilen, das
# Ziel ist ein echter Baum mit echten mtimes.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
W2U_LIB_ONLY=1 . "$_Root/pull.sh"

_Tmp="$(mktemp -d)"
trap 'rm -rf "$_Tmp"' EXIT
_DstRoot="$_Tmp/dst"; mkdir -p "$_DstRoot/Bild" "$_DstRoot/Neu"
_TmpDir="$_Tmp/work"; mkdir -p "$_TmpDir"
_LogDir="$_Tmp/logs"; mkdir -p "$_LogDir"
_ResultFile="$_TmpDir/results"; : > "$_ResultFile"
_StartTs="$(date +%s)"

# Das Dateisystem muss die Grenzwerte selbst darstellen koennen, sonst ist der
# Test nicht durchfuehrbar (nicht getestet, nicht bestanden).
echo x > "$_DstRoot/Bild/a.pdf"
if ! touch -d "@$_ClampMin" "$_DstRoot/Bild/a.pdf" 2>/dev/null \
    || [ "$(w2u_mtime_epoch "$_DstRoot/Bild/a.pdf")" != "$_ClampMin" ]; then
    t_skip "Dateisystem/touch kann mtime $_ClampMin nicht setzen"
    t_summary
fi
echo y > "$_DstRoot/Bild/b.pdf"
if ! touch -d "@$_ClampMax" "$_DstRoot/Bild/b.pdf" 2>/dev/null \
    || [ "$(w2u_mtime_epoch "$_DstRoot/Bild/b.pdf")" != "$_ClampMax" ]; then
    t_skip "Dateisystem/touch kann mtime $_ClampMax nicht setzen"
    t_summary
fi
echo z > "$_DstRoot/Neu/c.txt"
touch -d "@1577836800" "$_DstRoot/Neu/c.txt"   # 2020-01-01, im Bereich

# --- Stub-rsync --------------------------------------------------------------
_Fake="$_Tmp/fake"; mkdir -p "$_Fake"
cat > "$_Fake/rsync" <<'FAKE_EOF'
#!/usr/bin/env bash
_D="$(dirname "$0")"
_Mode=main
_Last=""
for _A in "$@"; do
    case "$_A" in
        --list-only) _Mode=list ;;
        --files-from=*) _Mode=content; cp "${_A#--files-from=}" "$_D/ff.copy" ;;
    esac
    _Last="$_A"
done
case "$_Mode" in
    main)
        cat "$_D/main.out"
        exit 0
        ;;
    list)
        _P="${_Last#rsync://stub/mod/}"
        awk -F '\t' -v p="$_P" '$1 == p { print $2 }' "$_D/list.map"
        exit 0
        ;;
    content)
        cat "$_D/content.out"
        [ -f "$_D/content.rc" ] && exit "$(cat "$_D/content.rc")"
        exit 0
        ;;
esac
FAKE_EOF
chmod +x "$_Fake/rsync"
_RsyncBin="$_Fake/rsync"
_SrcUrl="rsync://stub/mod"

_Reset() {
    rm -f "$_Fake/main.out" "$_Fake/list.map" "$_Fake/content.out" "$_Fake/content.rc" "$_Fake/ff.copy"
    : > "$_Fake/main.out"; : > "$_Fake/list.map"; : > "$_Fake/content.out"
}
_L1899='-rw-r--r--              2 1899/12/28 10:00:00 a.pdf'
_L7600='-rw-r--r--              2 7600/05/20 10:00:00 b.pdf'
_L2020='-rw-r--r--              2 2020/01/02 10:00:00 c.txt'

# --- Fall 1: Datum ausserhalb des Bereichs -> Warnung und PASS ---------------
_Reset
printf '%s\n' '>f..t...... Bild/a.pdf' '>f..t...... Bild/b.pdf' > "$_Fake/main.out"
printf 'Bild/a.pdf\t%s\nBild/b.pdf\t%s\n' "$_L1899" "$_L7600" > "$_Fake/list.map"
printf '%s\n' '.f..t...... Bild/a.pdf' '.f..t...... Bild/b.pdf' > "$_Fake/content.out"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "FALL 1: Datum ausserhalb des ext4-Bereichs (1899/7600) -> Verify PASS"
t_assert_eq "" "$_Out" "FALL 1: der Verify gibt nichts aus (verify.log bliebe leer, kein Befund)"
_Clamp="$(w2u_clamp_path)"
t_assert_eq "2" "$(awk 'END { print NR }' "$_Clamp")" "FALL 1: beide Dateien stehen in verify-ausnahmen.log (gezaehlt)"
_Txt="$(cat "$_Clamp")"
t_assert_contains "$_Txt" "Bild/a.pdf	Quelle=1899/12/28 10:00:00	Ziel=1901/12/13 20:45:52 UTC" "FALL 1: Pfad, Quellwert und Zielwert der Untergrenze"
t_assert_contains "$_Txt" "Bild/b.pdf	Quelle=7600/05/20 10:00:00	Ziel=2446/05/10 22:38:55 UTC" "FALL 1: Pfad, Quellwert und Zielwert der Obergrenze"
t_assert_eq "$(printf 'Bild/a.pdf\nBild/b.pdf')" "$(cat "$_Fake/ff.copy")" "FALL 1: der Pruefsummenlauf bekommt genau die beiden Kandidaten"

# Bericht: PASS mit eigener, gezaehlter Warnung.
mkdir -p "$_TmpDir/chunks"; : > "$_TmpDir/chunks/chunk.aa"
_ChunkListFile="$_TmpDir/chunks.list"
printf '%s\n' "$_TmpDir/chunks/chunk.aa" > "$_ChunkListFile"
printf 'chunk.aa\t0\t1\n' > "$_ResultFile"
_DoVerify=0
_VerifyState="sauber"
_Out="$(w2u_report 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "FALL 1: Bericht ist PASS"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "FALL 1: Ergebnis steht im Klartext"
t_assert_contains "$_Out" "WARNUNG         : 2 Datei(en) mit Datum ausserhalb" "FALL 1: eigene Warnung mit Zahl im Bericht"
t_assert_contains "$_Out" "Bild/a.pdf	Quelle=1899/12/28 10:00:00	Ziel=1901/12/13 20:45:52 UTC" "FALL 1: der Bericht nennt Pfad, Quell- und Zielwert"
_VerifyState=""

# --- Fall 2: echte mtime-Abweichung IM Bereich -> FAIL -----------------------
_Reset
printf '%s\n' '>f..t...... Neu/c.txt' > "$_Fake/main.out"
printf 'Neu/c.txt\t%s\n' "$_L2020" > "$_Fake/list.map"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FALL 2: mtime-Abweichung im darstellbaren Bereich -> FAIL"
t_assert_contains "$_Out" "Neu/c.txt" "FALL 2: der Befund wird genannt"
t_assert_eq "no" "$([ -e "$_Clamp" ] && echo yes || echo no)" "FALL 2: keine Ausnahmenliste"

# Ziel liegt auf der Grenze, Quelle aber IM Bereich: Zufall/Fehler, keine Klemmung.
touch -d "@$_ClampMin" "$_DstRoot/Neu/c.txt"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FALL 2b: Ziel auf der Grenze, Quelle im Bereich (2020) -> FAIL"
# Quelle auf der falschen Seite der Grenze (Ziel=Min, Quelle=7600) -> FAIL
printf 'Neu/c.txt\t%s\n' '-rw-r--r--              2 7600/05/20 10:00:00 c.txt' > "$_Fake/list.map"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FALL 2c: Ziel=Untergrenze, Quelle jenseits der OBERgrenze -> FAIL"
# Quelle nicht ermittelbar -> FAIL
: > "$_Fake/list.map"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FALL 2d: Quellwert nicht ermittelbar -> FAIL"
touch -d "@1577836800" "$_DstRoot/Neu/c.txt"

# Gemischt: eine geklemmte und eine echte Abweichung -> FAIL, echte genannt.
_Reset
printf '%s\n' '>f..t...... Bild/a.pdf' '>f..t...... Neu/c.txt' > "$_Fake/main.out"
printf 'Bild/a.pdf\t%s\nNeu/c.txt\t%s\n' "$_L1899" "$_L2020" > "$_Fake/list.map"
printf '%s\n' '.f..t...... Bild/a.pdf' > "$_Fake/content.out"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FALL 2e: geklemmte UND echte Abweichung -> FAIL"
t_assert_contains "$_Out" "Neu/c.txt" "FALL 2e: die echte Abweichung wird genannt"
t_assert_eq "Bild/a.pdf" "$(cat "$_Fake/ff.copy")" "FALL 2e: nur der Kandidat geht in den Pruefsummenlauf"

# --- Fall 3: Inhalts-/Groessenabweichung -> FAIL -----------------------------
_Reset
printf '%s\n' '>f..t...... Bild/a.pdf' > "$_Fake/main.out"
printf 'Bild/a.pdf\t%s\n' "$_L1899" > "$_Fake/list.map"
printf '%s\n' '>fc.t...... Bild/a.pdf' > "$_Fake/content.out"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FALL 3: Inhalt per Pruefsumme verschieden (geklemmtes Datum) -> FAIL"
t_assert_contains "$_Out" "Bild/a.pdf" "FALL 3: die Datei wird genannt"
t_assert_eq "no" "$([ -e "$_Clamp" ] && echo yes || echo no)" "FALL 3: keine Ausnahme eingetragen"

printf '%s\n' '.f..t...... Bild/a.pdf' > "$_Fake/content.out"
printf '1\n' > "$_Fake/content.rc"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FALL 3b: Pruefsummenlauf scheitert (rc 1) -> FAIL"
rm -f "$_Fake/content.rc"

_Reset
printf '%s\n' '>f.st...... Bild/a.pdf' > "$_Fake/main.out"
printf 'Bild/a.pdf\t%s\n' "$_L1899" > "$_Fake/list.map"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FALL 3c: Groesse UND Zeit verschieden an der Grenze -> FAIL"
printf '%s\n' '>f..t...... Bild/a.pdf' '>f+++++++++ Neu/neu.txt' > "$_Fake/main.out"
_Out="$(w2u_verify 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "FALL 3d: fehlende Datei neben geklemmter -> FAIL"
t_assert_contains "$_Out" "Neu/neu.txt" "FALL 3d: die fehlende Datei wird genannt"

# Veraltete Ausnahmenliste eines frueheren Laufs darf nicht im Bericht landen.
printf 'alt\n' > "$_Clamp"
_Reset
w2u_verify >/dev/null 2>&1
t_assert_eq "no" "$([ -e "$_Clamp" ] && echo yes || echo no)" "alte Ausnahmenliste wird zu Laufbeginn entfernt"

t_summary
