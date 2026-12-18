#!/usr/bin/env python3
"""Unit-Tests fuer linux/w2u (Issue #9).

systemctl, journalctl und sudo sind Attrappen im PATH, die ihre Aufrufe
protokollieren. pull.sh ist eine Attrappe (W2U_PULL), die Statusdatei und
Exit-Code vorgibt. Laeuft auf macOS und Linux ohne root.
"""
import importlib.machinery
import importlib.util
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
W2U_PATH = ROOT / "linux" / "w2u"


def load_w2u():
    loader = importlib.machinery.SourceFileLoader("w2u", str(W2U_PATH))
    spec = importlib.util.spec_from_loader("w2u", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def write_exec(path: Path, body: str):
    path.write_text(body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.etc = self.tmp / "etc"
        self.var = self.tmp / "var"
        self.bin = self.tmp / "bin"
        self.dst = self.tmp / "dst"
        for d in (self.etc / "jobs", self.var, self.bin, self.dst):
            d.mkdir(parents=True)
        self.calls = self.tmp / "calls"
        self.calls.write_text("")
        # Attrappen: protokollieren argv, systemctl show liefert Werte aus Datei
        write_exec(self.bin / "sudo", '#!/bin/sh\n[ "$1" = "-n" ] && shift\nexec "$@"\n')
        write_exec(self.bin / "systemctl", f'''#!/bin/sh
echo "systemctl $*" >> "{self.calls}"
if [ "$1" = "show" ]; then
    _U=""
    for _A in "$@"; do case "$_A" in win2unix@*) _U="$_A" ;; esac; done
    _F="{self.tmp}/show.$_U"
    if [ -f "$_F" ]; then cat "$_F"; else printf 'ActiveState=inactive\\nSubState=dead\\nNRestarts=0\\nUnitFileState=disabled\\nExecMainStatus=0\\n'; fi
fi
exit 0
''')
        write_exec(self.bin / "journalctl", f'#!/bin/sh\necho "journalctl $*" >> "{self.calls}"\necho "log-zeile"\n')
        self.env_backup = dict(os.environ)
        os.environ["PATH"] = f"{self.bin}:{os.environ['PATH']}"
        os.environ["W2U_ETC"] = str(self.etc)
        os.environ["W2U_VAR"] = str(self.var)
        self.w2u = load_w2u()
        self.me = f"{os.getuid()}:{os.getgid()}"

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.env_backup)
        subprocess.run(["rm", "-rf", str(self.tmp)])

    def show(self, name, **kv):
        (self.tmp / f"show.win2unix@{name}.service").write_text(
            "".join(f"{k}={v}\n" for k, v in kv.items()))


class TestHelpers(Base):
    def test_windows_path_to_url(self):
        f = self.w2u.source_url
        self.assertEqual(f("192.168.2.3", r"E:\Konvertierung_tomedo\S1_S3\BRIEFE"),
                         "rsync://192.168.2.3/e/Konvertierung_tomedo/S1_S3/BRIEFE")
        # Schraegstrich am Ende = nur der Inhalt (wie bei rsync): bleibt stehen.
        self.assertEqual(f("10.0.0.1", "f:/SonoGDT/Bildarchiv/"),
                         "rsync://10.0.0.1/f/SonoGDT/Bildarchiv/")
        self.assertEqual(f("10.0.0.1", "F:\\SonoGDT\\Bildarchiv\\"),
                         "rsync://10.0.0.1/f/SonoGDT/Bildarchiv/")
        self.assertEqual(f("", "rsync://h/e/x/"), "rsync://h/e/x/")
        self.assertEqual(f("10.0.0.1", r"F:\Ordner mit Leerzeichen\Größe"),
                         "rsync://10.0.0.1/f/Ordner mit Leerzeichen/Größe")
        self.assertEqual(f("", "rsync://h/e/x"), "rsync://h/e/x")
        with self.assertRaises(ValueError):
            f("10.0.0.1", "F:\\")          # ganzes Laufwerk: Name fehlt
        with self.assertRaises(ValueError):
            f("", r"F:\x")                # IP fehlt

    def test_job_names(self):
        ok = self.w2u.valid_name
        self.assertTrue(ok("s3-briefe_2"))
        for bad in ("", "../x", "a/b", "Gross", "x" * 41, "a b", "-", "a.b"):
            self.assertFalse(ok(bad), bad)


class TestAdd(Base):
    def test_add_writes_conf(self):
        self.w2u.add("albis", "rsync://h/f/A/BRIEFE", str(self.dst), self.me, jobs=4, newdays=365)
        conf = self.w2u.read_job("albis")
        self.assertEqual(conf["SRC"], "rsync://h/f/A/BRIEFE")
        self.assertEqual(conf["DST"], str(self.dst))
        self.assertEqual(conf["OWNER"], self.me)
        self.assertEqual(conf["JOBS"], "4")
        self.assertEqual(conf["NEWDAYS"], "365")

    def test_add_rejects(self):
        add = self.w2u.add
        with self.assertRaises(ValueError):
            add("../x", "rsync://h/f/A", str(self.dst), self.me)
        with self.assertRaises(ValueError):
            add("a", "rsync://h/f/A", "relativ/pfad", self.me)  # kein absoluter Pfad
        with self.assertRaises(ValueError):
            add("a", "rsync://h/f/A", str(self.dst), "gibtsnicht-w2u:gibtsnicht-w2u")
        add("a", "rsync://h/f/X/BRIEFE", str(self.dst), self.me)
        with self.assertRaises(ValueError):                      # gleiches Ziel
            add("b", "rsync://k/e/Y/BRIEFE", str(self.dst), self.me)
        with self.assertRaises(ValueError):                      # gleicher Name
            add("a", "rsync://h/f/Z/ANDERS", str(self.dst), self.me)


class TestAddInhalt(Base):
    """Schraegstrich am Ende: der INHALT kommt in das angegebene Ziel."""

    def test_folder_mode_creates_missing_dst(self):
        conf = self.w2u.add("a", "rsync://h/f/A/Bilder", str(self.dst / "neu" / "tief"), self.me)
        self.assertEqual(self.w2u.target_of(conf), str(self.dst / "neu" / "tief" / "Bilder"))
        self.assertNotIn("NAME", conf)

    def test_content_mode(self):
        conf = self.w2u.add("c", "rsync://h/f/A/Bilder/", str(self.dst / "BRIEFE"), self.me)
        self.assertEqual(conf["SRC"], "rsync://h/f/A/Bilder")
        self.assertEqual(conf["DST"], str(self.dst))
        self.assertEqual(conf["NAME"], "BRIEFE")
        self.assertEqual(self.w2u.target_of(self.w2u.read_job("c")), str(self.dst / "BRIEFE"))

    def test_content_mode_target_must_be_empty(self):
        (self.dst / "VOLL").mkdir()
        (self.dst / "VOLL" / "fremd.txt").write_text("x")
        with self.assertRaises(ValueError):
            self.w2u.add("c", "rsync://h/f/A/Bilder/", str(self.dst / "VOLL"), self.me)
        (self.dst / "LEER").mkdir()
        self.w2u.add("d", "rsync://h/f/A/Bilder/", str(self.dst / "LEER"), self.me)
        with self.assertRaises(ValueError):
            self.w2u.add("e", "rsync://h/f/A/Bilder/", "/", self.me)

    def test_run_passes_name_and_anlegen(self):
        self.w2u.add("c", "rsync://h/f/A/Bilder/", str(self.dst / "BRIEFE"), self.me)
        script = self.tmp / "fake-pull.sh"
        write_exec(script, f"""#!/bin/sh
echo "$@" > "{self.tmp}/pull-args"
exit 1
""")
        os.environ["W2U_PULL"] = str(script)
        self.w2u.cmd_run("c")
        args = (self.tmp / "pull-args").read_text()
        self.assertIn("--anlegen", args)
        self.assertIn("--name BRIEFE", args)
        self.assertIn(f"rsync://h/f/A/Bilder {self.dst}", args)


class TestControl(Base):
    def test_start_stop_use_sudo_systemctl(self):
        self.w2u.add("j1", "rsync://h/f/A/N", str(self.dst), self.me)
        self.w2u.cmd_start("j1")
        self.w2u.cmd_stop("j1")
        self.w2u.cmd_restart("j1")
        calls = self.calls.read_text()
        self.assertIn("systemctl enable --now win2unix@j1.service", calls)
        self.assertIn("systemctl disable --now win2unix@j1.service", calls)
        self.assertIn("systemctl restart win2unix@j1.service", calls)

    def test_start_resets_fail_streak(self):
        self.w2u.add("j1", "rsync://h/f/A/N", str(self.dst), self.me)
        jd = self.var / "j1"
        jd.mkdir()
        (jd / "runs").write_text("attempts=5\nfail_streak=3\ngiven_up=1\n")
        self.w2u.cmd_start("j1")
        runs = self.w2u.read_kv(jd / "runs")
        self.assertEqual(runs["fail_streak"], "0")
        self.assertEqual(runs["given_up"], "0")

    def test_remove_refuses_running(self):
        self.w2u.add("j1", "rsync://h/f/A/N", str(self.dst), self.me)
        self.show("j1", ActiveState="active", SubState="running", NRestarts=0,
                  UnitFileState="enabled", ExecMainStatus=0)
        with self.assertRaises(ValueError):
            self.w2u.cmd_remove("j1")
        self.show("j1", ActiveState="inactive", SubState="dead", NRestarts=0,
                  UnitFileState="disabled", ExecMainStatus=0)
        self.w2u.cmd_remove("j1")
        self.assertFalse((self.etc / "jobs" / "j1.conf").exists())


class TestRun(Base):
    """w2u run: Exit-Politik laut Spec."""

    def fake_pull(self, rc, result=""):
        script = self.tmp / "fake-pull.sh"
        write_exec(script, f'''#!/bin/sh
echo "$@" > "{self.tmp}/pull-args"
_St=""
while [ $# -gt 0 ]; do
    [ "$1" = "--status-file" ] && _St="$2"
    shift
done
printf 'phase=done\\nresult={result}\\n' > "$_St"
exit {rc}
''')
        os.environ["W2U_PULL"] = str(script)

    def run_job(self):
        return self.w2u.cmd_run("j1")

    def setUp(self):
        super().setUp()
        self.w2u.add("j1", "rsync://h/f/A/N", str(self.dst), self.me, jobs=3, newdays=30)

    def runs(self):
        return self.w2u.read_kv(self.var / "j1" / "runs")

    def test_pass(self):
        self.fake_pull(0, "PASS")
        self.assertEqual(self.run_job(), 0)
        args = (self.tmp / "pull-args").read_text()
        for part in ("--status-file", "--log-dir", f"--chown {self.me}", "--jobs 3",
                     "--neu-zuerst 30", "rsync://h/f/A/N", str(self.dst)):
            self.assertIn(part, args)
        self.assertEqual(self.runs()["fail_streak"], "0")
        self.assertIn("systemctl disable win2unix@j1.service", self.calls.read_text())

    def test_setup_error_is_3(self):
        self.fake_pull(3)
        self.assertEqual(self.run_job(), 3)

    def test_transient_abort_retries_forever(self):
        self.fake_pull(1, "")
        for _ in range(5):
            self.assertEqual(self.run_job(), 1)
        self.assertEqual(self.runs()["fail_streak"], "0")

    def test_three_fail_verdicts_give_up(self):
        self.fake_pull(1, "FAIL")
        self.assertEqual(self.run_job(), 1)
        self.assertEqual(self.run_job(), 1)
        self.assertEqual(self.run_job(), 3)
        self.assertEqual(self.runs()["fail_streak"], "3")
        self.assertEqual(self.runs()["given_up"], "1")

    def test_pass_resets_streak(self):
        self.fake_pull(1, "FAIL")
        self.run_job()
        self.fake_pull(0, "PASS")
        self.run_job()
        self.assertEqual(self.runs()["fail_streak"], "0")

    def test_stop_signal_ends_cleanly(self):
        # systemctl stop schickt SIGTERM: w2u run reicht es weiter und endet
        # mit 0 - ein bewusster Stopp ist kein Fehler (sonst "failed").
        script = self.tmp / "slow-pull.sh"
        write_exec(script, "#!/bin/sh\ntrap 'exit 130' TERM\nsleep 30 & wait\n")
        os.environ["W2U_PULL"] = str(script)
        import threading
        def term():
            time.sleep(1.0)
            os.kill(os.getpid(), signal.SIGTERM)
        import signal, time
        t = threading.Thread(target=term)
        t.start()
        rc = self.run_job()
        t.join()
        self.assertEqual(rc, 0)

    def test_exit3_disables_unit(self):
        # Einrichtungsfehler/aufgegeben: nach einem Reboot NICHT erneut laufen.
        self.fake_pull(3)
        self.assertEqual(self.run_job(), 3)
        self.assertIn("systemctl disable win2unix@j1.service", self.calls.read_text())

    def test_broken_conf_is_3(self):
        conf = self.etc / "jobs" / "j1.conf"
        conf.write_text(conf.read_text().replace("JOBS=3", "JOBS=abc"))
        self.assertEqual(self.run_job(), 3)
        conf.write_text("OWNER=x:y\n")                       # SRC/DST fehlen
        self.assertEqual(self.run_job(), 3)

    def test_bad_name_rejected_in_run(self):
        self.assertEqual(self.w2u.cmd_run("../etc/passwd"), 3)


class TestState(Base):
    def setUp(self):
        super().setUp()
        self.w2u.add("j1", "rsync://h/f/A/N", str(self.dst), self.me)
        self.jd = self.var / "j1"
        self.jd.mkdir()

    def st(self, **kv):
        (self.jd / "status").write_text("".join(f"{k}={v}\n" for k, v in kv.items()))

    def label(self):
        return self.w2u.job_state("j1")["label"]

    def test_labels(self):
        import time
        now = int(time.time())
        self.assertEqual(self.label(), "neu")
        self.show("j1", ActiveState="active", SubState="running", NRestarts=0,
                  UnitFileState="enabled", ExecMainStatus=0)
        self.st(phase="parallel", updated=now, chunks_total=10, chunks_done=4)
        self.assertEqual(self.label(), "läuft")
        self.st(phase="parallel", updated=now - 900)
        self.assertEqual(self.label(), "keine Antwort")
        self.show("j1", ActiveState="activating", SubState="auto-restart", NRestarts=2,
                  UnitFileState="enabled", ExecMainStatus=1)
        self.assertEqual(self.label(), "startet neu")
        self.show("j1", ActiveState="inactive", SubState="dead", NRestarts=0,
                  UnitFileState="disabled", ExecMainStatus=0)
        self.st(phase="done", result="PASS", updated=now)
        self.assertEqual(self.label(), "erledigt")
        self.st(phase="preflight", result="", updated=now)
        self.assertEqual(self.label(), "gestoppt")
        self.show("j1", ActiveState="failed", SubState="failed", NRestarts=0,
                  UnitFileState="disabled", ExecMainStatus=1)
        self.assertEqual(self.label(), "abgebrochen")      # nicht "Konfig-Fehler"
        self.show("j1", ActiveState="failed", SubState="failed", NRestarts=0,
                  UnitFileState="enabled", ExecMainStatus=3)
        self.assertEqual(self.label(), "Konfig-Fehler")
        (self.jd / "runs").write_text("fail_streak=3\ngiven_up=1\n")
        self.assertEqual(self.label(), "aufgegeben")

    def test_progress_while_listing(self):
        self.st(phase="neu-zuerst", updated=1)
        self.assertEqual(self.w2u.job_state("j1")["progress"], "liste Quelle …")

    def test_progress_fields(self):
        self.st(phase="parallel", chunks_total=10, chunks_done=4, kb_dst=2097152,
                updated=1, message="x")
        s = self.w2u.job_state("j1")
        self.assertEqual(s["phase"], "parallel")
        self.assertEqual(s["progress"], "4/10")
        self.assertEqual(s["gb"], "2.0 GB")


    def test_eta_only_while_running_and_fresh(self):
        import time
        now = int(time.time())
        self.show("j1", ActiveState="active", SubState="running", NRestarts=0,
                  UnitFileState="enabled", ExecMainStatus=0)
        self.st(phase="parallel", chunks_total=10, chunks_done=4, eta=7200, eta_at=now, updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "00:02:00")
        # im Vorlauf: Restzeit nur der neuen Dateien, so gekennzeichnet
        self.st(phase="neu-zuerst", new_chunks=10, new_done=4, eta=7200, eta_at=now, updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "neu 00:02:00")
        # veraltete Schaetzung (Herzschlag lange still): nichts anzeigen
        self.st(phase="parallel", chunks_total=10, chunks_done=4, eta=7200, eta_at=now - 900,
                updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "")
        # Phase ohne Schaetzung (Sweep/Verify): nichts anzeigen
        self.st(phase="sweep", eta=7200, eta_at=now, updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "")
        # gestoppter Dienst: nichts anzeigen
        self.show("j1", ActiveState="inactive", SubState="dead", NRestarts=0,
                  UnitFileState="disabled", ExecMainStatus=0)
        self.st(phase="parallel", chunks_total=10, chunks_done=4, eta=7200, eta_at=now, updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "")


    # ---- Issue #18: Restzeit nach Bytes ------------------------------------
    def _running(self):
        self.show("j1", ActiveState="active", SubState="running", NRestarts=0,
                  UnitFileState="enabled", ExecMainStatus=0)

    def test_eta_basis(self):
        import time
        now = int(time.time())
        self._running()
        # W1: Bytes -> ohne Tilde
        self.st(phase="parallel", chunks_total=10, chunks_done=4, eta=7200, eta_at=now,
                eta_basis="bytes", updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "00:02:00")
        self.st(phase="parallel", chunks_total=10, chunks_done=4, eta=7200, eta_at=now,
                eta_basis="bytes-bloecke", updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "00:02:00")
        # W2: Chunk-Rueckfall -> grob, mit Tilde
        self.st(phase="parallel", chunks_total=10, chunks_done=4, eta=7200, eta_at=now,
                eta_basis="chunks", updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "~00:02:00")
        # W3: Neustart, vorhandene Chunks werden geprueft
        self.st(phase="parallel", chunks_total=10, chunks_done=4, eta="", eta_at=now,
                eta_basis="prueft", updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "prüft")
        # stockt bleibt stockt
        self.st(phase="parallel", chunks_total=10, chunks_done=4, eta="stockt", eta_at=now,
                eta_basis="bytes", updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "stockt")
        # W4: Vorlauf, Chunk-Rueckfall
        self.st(phase="neu-zuerst", new_total=5, new_chunks=10, new_done=4, eta=7200, eta_at=now,
                eta_basis="chunks", updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "neu ~00:02:00")
        # W5: alter pull.sh ohne eta_basis -> wie bisher
        self.st(phase="parallel", chunks_total=10, chunks_done=4, eta=7200, eta_at=now, updated=now)
        self.assertEqual(self.w2u.job_state("j1")["eta"], "00:02:00")

    def test_progress_bytes(self):
        # W6: Prozent aus den Bytes
        self.st(phase="parallel", chunks_total=95, chunks_done=0, bytes_total=100, bytes_open=63,
                updated=1)
        self.assertEqual(self.w2u.job_state("j1")["progress"], "0/95 37%")
        # W7: ohne bytes_total wie bisher
        self.st(phase="parallel", chunks_total=95, chunks_done=0, bytes_total="", bytes_open="",
                updated=1)
        self.assertEqual(self.w2u.job_state("j1")["progress"], "0/95")
        # Vorlauf: Prozent hinter der Dateizahl
        self.st(phase="neu-zuerst", new_total=250064, new_chunks=10, new_done=4, bytes_total=1000,
                bytes_open=630, updated=1)
        self.assertEqual(self.w2u.job_state("j1")["progress"], "neu 4/10 (250k) 37%")
        # nach der Phase (Sweep, Verify, done): keine Prozent aus alten Feldern
        self.st(phase="sweep", chunks_total=95, chunks_done=95, bytes_total=100, bytes_open=63,
                updated=1)
        self.assertEqual(self.w2u.job_state("j1")["progress"], "95/95")

    def test_rest_cell_fits(self):
        # W8: "neu ~00:02:00" passt in die 13 Zeichen der REST-Spalte
        import time
        now = int(time.time())
        self._running()
        self.st(phase="neu-zuerst", new_total=5, new_chunks=10, new_done=4, eta=7200, eta_at=now,
                eta_basis="chunks", updated=now)
        s = self.w2u.job_state("j1")
        row = self.w2u.render_rows([s], {})[0]
        self.assertIn("neu ~00:02:00", row)

    def test_rest_prueft_mit_chunk_eta(self):
        # Review #18: beim Neustart (prueft) bleibt die Chunk-Restzeit sichtbar,
        # grob mit "~"; ohne Zahl steht "prüft". Passt mit "neu " in 13 Zeichen.
        import time
        now = int(time.time())
        self._running()
        self.st(phase="neu-zuerst", new_total=5, new_chunks=10, new_done=4, eta=2700, eta_at=now,
                eta_basis="prueft", updated=now)
        s = self.w2u.job_state("j1")
        self.assertEqual(s["eta"], "neu ~00:00:45")
        row = self.w2u.render_rows([s], {})[0]
        self.assertIn("neu ~00:00:45", row)
        self.assertEqual(self.w2u._fmt_rest("", "prueft"), "prüft")
        self.assertEqual(self.w2u._fmt_rest("stockt", "prueft"), "prüft")
        self.assertEqual(self.w2u._fmt_rest("2700", "prueft"), "~00:00:45")


class TestEtaFormat(Base):
    def test_fmt(self):
        f = self.w2u.fmt_eta
        self.assertEqual(f(""), "")
        self.assertEqual(f("abc"), "")
        self.assertEqual(f("stockt"), "stockt")
        self.assertEqual(f("0"), "00:00:01")
        self.assertEqual(f("59"), "00:00:01")
        self.assertEqual(f("1500"), "00:00:25")
        self.assertEqual(f("3600"), "00:01:00")
        self.assertEqual(f("8400"), "00:02:20")
        self.assertEqual(f("86400"), "01:00:00")
        self.assertEqual(f(str(2 * 86400 + 3 * 3600 + 59)), "02:03:00")
        self.assertEqual(f(str(400 * 86400)), ">99 Tage")

    def test_short_num(self):
        f = self.w2u._short_num
        self.assertEqual(f("472"), "472")
        self.assertEqual(f("250064"), "250k")
        self.assertEqual(f("2700000"), "2.7M")


class TestRender(Base):
    def test_rows(self):
        states = [{"name": "albis-brf", "src": "rsync://10.3.208.159/f/Konv/Albis/AlbisWin/BRIEFE",
                   "label": "läuft", "phase": "parallel", "progress": "412/980", "gb": "183.0 GB",
                   "restarts": "0", "eta": "02:03:00"},
                  {"name": "s3", "src": "rsync://192.168.2.3/e/X/BRIEFE", "label": "erledigt",
                   "phase": "done", "progress": "", "gb": "", "restarts": "2", "eta": ""}]
        rows = self.w2u.render_rows(states, {"albis-brf": "42 MB/s"})
        self.assertEqual(len(rows), 2)
        self.assertIn("albis-brf", rows[0])
        self.assertIn("10.3.208.159 f:/…/BRI", rows[0])
        for st in ("startet neu", "Konfig-Fehler"):
            row = self.w2u.render_rows([dict(states[0], label=st)], {})[0]
            self.assertIn(st, row)
        self.assertIn("412/980 183.0 GB 42 MB/s", rows[0])
        self.assertIn("02:03:00", rows[0])
        self.assertIn("erledigt ✓", rows[1])
        self.assertEqual(len(rows[0]), len(rows[1]))

    def test_fortschritt_schneidet_kein_wort(self):
        # Review #18: "neu 1200/2500 (250k) 37%" + GB + Rate passt nicht in 36
        # Zeichen. Statt "... 1297.3 GB 4" faellt die Rate ganz weg.
        st = {"name": "j", "src": "rsync://h/f/X", "label": "läuft", "phase": "neu-zuerst",
              "progress": "neu 1200/2500 (250k) 37%", "gb": "1297.3 GB", "restarts": "0", "eta": ""}
        row = self.w2u.render_rows([st], {"j": "40 MB/s"})[0]
        self.assertIn("neu 1200/2500 (250k) 37% 1297.3 GB  ", row)
        st2 = dict(st, phase="parallel", progress="1200/2500 37%")
        row2 = self.w2u.render_rows([st2], {"j": "140 MB/s"})[0]
        self.assertIn("1200/2500 37% 1297.3 GB 140 MB/s", row2)


class TestQuelleAus(Base):
    """Issue #24 (M10): die Windows-Quelle schaltet sich nach N Tagen ohne
    Zugriff ab. pull.sh schreibt src_seen (Epoch des letzten Kontakts) und
    src_idle_days (N) in den Status; w2u zeigt src_seen + N Tage."""

    def setUp(self):
        super().setUp()
        self.tz_backup = os.environ.get("TZ")
        os.environ["TZ"] = "UTC"
        import time
        time.tzset()
        self.w2u.add("j1", "rsync://h/f/A/N", str(self.dst), self.me)
        self.jd = self.var / "j1"
        self.jd.mkdir()

    def tearDown(self):
        super().tearDown()
        import time
        # Base.tearDown hat os.environ (samt TZ) schon zurueckgesetzt - tzset
        # uebernimmt das nur noch fuer die Zeitfunktionen.
        time.tzset()

    def st(self, **kv):
        (self.jd / "status").write_text("".join(f"{k}={v}\n" for k, v in kv.items()))

    def test_src_close(self):
        f = self.w2u.src_close
        # 1766059200 = 18.12.2025 12:00 UTC
        self.assertEqual(f({"src_seen": "1766059200", "src_idle_days": "30"}), "17.01.2026")
        self.assertEqual(f({"src_seen": "1766059200", "src_idle_days": ""}), "")
        self.assertEqual(f({"src_seen": "", "src_idle_days": "30"}), "")
        self.assertEqual(f({}), "")
        self.assertEqual(f({"src_seen": "abc", "src_idle_days": "30"}), "")
        self.assertEqual(f({"src_seen": "1766059200", "src_idle_days": "x"}), "")
        self.assertEqual(f({"src_seen": "1766059200", "src_idle_days": "0"}), "")
        self.assertEqual(f({"src_seen": "1766059200", "src_idle_days": "-3"}), "")
        self.assertEqual(f({"src_seen": "99999999999999999999", "src_idle_days": "30"}), "")

    def test_job_state_has_src_close(self):
        self.st(phase="done", result="PASS", updated=1, src_seen=1766059200, src_idle_days=30)
        self.assertEqual(self.w2u.job_state("j1")["src_close"], "17.01.2026")
        self.st(phase="done", result="PASS", updated=1)
        self.assertEqual(self.w2u.job_state("j1")["src_close"], "")

    def list_out(self):
        import contextlib
        import io
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            self.w2u.cmd_list()
        return buf.getvalue()

    def test_cmd_list_zusatzzeile_nur_wenn_nicht_laufend(self):
        import time
        now = int(time.time())
        seen = now - 86400          # gestern: Frist endet in 29 Tagen
        want = time.strftime("%d.%m.%Y", time.localtime(seen + 30 * 86400))
        self.st(phase="done", result="PASS", updated=now, src_seen=seen, src_idle_days=30)
        out = self.list_out().splitlines()
        self.assertEqual(len(out), 3)
        self.assertIn("erledigt", out[1])
        self.assertEqual(out[2], f"  └ Quelle schließt frühestens am {want}")
        # laeuft: keine Zusatzzeile (der Lauf fragt selbst und schiebt die Frist)
        self.show("j1", ActiveState="active", SubState="running", NRestarts=0,
                  UnitFileState="enabled", ExecMainStatus=0)
        self.st(phase="parallel", updated=now, src_seen=seen, src_idle_days=30)
        self.assertEqual(len(self.list_out().splitlines()), 2)
        # "keine Antwort" (Dienst laeuft, nur der Herzschlag ist alt): der Lauf
        # schiebt die Frist ebenfalls - keine Zusatzzeile
        self.st(phase="parallel", updated=now - self.w2u.STALE_SECS - 60,
                src_seen=seen, src_idle_days=30)
        self.assertEqual(self.w2u.job_state("j1")["label"], "keine Antwort")
        self.assertEqual(len(self.list_out().splitlines()), 2)
        self.show("j1", ActiveState="activating", SubState="auto-restart", NRestarts=1,
                  UnitFileState="enabled", ExecMainStatus=1)
        self.assertEqual(len(self.list_out().splitlines()), 2)

    def test_cmd_list_frist_abgelaufen(self):
        # Review: ein laengst erledigter Auftrag darf kein kuenftiges Ereignis
        # melden - die Frist ist vorbei, die Quelle vermutlich weg.
        import time
        now = int(time.time())
        seen = now - 40 * 86400
        want = time.strftime("%d.%m.%Y", time.localtime(seen + 30 * 86400))
        self.st(phase="done", result="PASS", updated=now, src_seen=seen, src_idle_days=30)
        out = self.list_out().splitlines()
        self.assertEqual(len(out), 3)
        self.assertEqual(out[2], f"  └ Quelle: Frist lief am {want} ab, vermutlich abgeschaltet")
        s = self.w2u.job_state("j1")
        self.assertEqual(self.w2u.src_line(s),
                         f" Quelle (Frist lief am {want} ab, vermutlich abgeschaltet): rsync://h/f/A/N")

    def test_cmd_list_ohne_wert_wie_bisher(self):
        import time
        now = int(time.time())
        self.st(phase="done", result="PASS", updated=now)
        out = self.list_out()
        states = [self.w2u.job_state("j1")]
        want = "  ".join(t.ljust(w) for t, w in self.w2u.COLS) + "\n" + \
            "\n".join(self.w2u.render_rows(states, {})) + "\n"
        self.assertEqual(out, want)
        self.st(phase="done", result="PASS", updated=now, src_seen="kaputt", src_idle_days=30)
        self.assertEqual(self.list_out(), want)

    def test_tui_detailzeile(self):
        import time
        now = int(time.time())
        seen = now - 86400
        want = time.strftime("%d.%m.%Y", time.localtime(seen + 30 * 86400))
        self.st(phase="done", result="PASS", updated=now, src_seen=seen, src_idle_days=30)
        s = self.w2u.job_state("j1")
        self.assertEqual(self.w2u.src_line(s),
                         f" Quelle (schließt frühestens am {want}): rsync://h/f/A/N")
        # lange Quelle (wie im Ernstfall, 85 Zeichen), TUI-Breite 80: das Datum
        # muss die Kuerzung ueberleben
        lang = dict(s, src="rsync://192.168.2.246/i/Konvertertierung_tomedo/Konverter_50770_S3/MediDok2CSV/Bilder")
        self.assertIn(want, self.w2u.src_line(lang)[:79])
        # laufender Auftrag: kein Datum (es waere zu frueh, der Lauf schiebt es)
        self.assertEqual(self.w2u.src_line(dict(s, label="läuft")), " Quelle: rsync://h/f/A/N")
        self.assertEqual(self.w2u.src_line(dict(s, label="keine Antwort")), " Quelle: rsync://h/f/A/N")
        self.st(phase="done", result="PASS", updated=now)
        s = self.w2u.job_state("j1")
        self.assertEqual(self.w2u.src_line(s), " Quelle: rsync://h/f/A/N")

    def test_tz_wird_zurueckgesetzt(self):
        # Review-Fund (abgelehnt, hier belegt): TZ=UTC sickert nicht in spaetere
        # Testklassen durch - Base.tearDown stellt os.environ wieder her.
        self.assertEqual(os.environ.get("TZ"), "UTC")
        backup = self.tz_backup
        self.tearDown()
        self.assertEqual(os.environ.get("TZ"), backup)
        self.setUp()


class TestTuiSafe(Base):
    def test_safe_addstr_clips_and_survives(self):
        class FakeScr:
            def __init__(self):
                self.out = []
            def getmaxyx(self):
                return (5, 20)
            def addstr(self, y, x, s, *a):
                if y >= 5 or x + len(s) > 20:
                    raise RuntimeError("zu breit")   # wie curses.error
                self.out.append((y, s))
        scr = FakeScr()
        self.w2u.safe_addstr(scr, 1, 0, "x" * 50, 0, err=RuntimeError)
        self.w2u.safe_addstr(scr, 9, 0, "unterhalb", 0, err=RuntimeError)
        self.w2u.safe_addstr(scr, -1, 0, "oberhalb", 0, err=RuntimeError)
        self.assertEqual(scr.out, [(1, "x" * 19)])


if __name__ == "__main__":
    unittest.main(verbosity=1)
