"""run_daemon.sh's process match (what `stop`, `restart`, `status`, `start`
and `fg` act on): the daemon's own interpreter only, never a process whose
command line merely contains the script name -- the board test's caller was
a shell (`ssh board 'cd ...; ./run_daemon.sh stop; ... uhd_rfsoc_daemon.py
...'`) that `stop` killed along with the daemon -- and of those only THIS
checkout's (its script by this checkout's absolute path): `stop` killed
another checkout's daemon too (T7)."""
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "..", "..", "run_daemon.sh")


def run_fn(fn, script_path):
    """The script's matcher functions, run on their own with SCRIPT =
    script_path (the script's commands need sudo and a board) -> stdout."""
    src = ('SCRIPT=$2; eval "$(sed -n \'/^script_of()/,/^}/p;/^pids()/,/^}/p;/^all_daemons()/,/^}/p\' "$1")"; '
           + fn)
    return subprocess.run(["bash", "-c", src, "bash", SCRIPT, script_path], capture_output=True, text=True,
                          check=True).stdout


def pids_of_script(script_path):
    return {int(x) for x in run_fn("pids", script_path).split()}


def all_daemons(script_path):
    return {int(x.split()[0]): x.split()[1] for x in run_fn("all_daemons", script_path).splitlines() if x}


@unittest.skipUnless(sys.platform.startswith("linux") and shutil.which("bash"), "needs /proc and bash")
class Pids(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.procs = []

    def tearDown(self):
        for p in self.procs:
            p.kill()
            p.wait()
        shutil.rmtree(self.tmp)

    def spawn(self, argv, cwd=None):
        p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, cwd=cwd)
        self.procs.append(p)
        return p.pid

    def fake(self, d):
        os.makedirs(d, exist_ok=True)
        f = os.path.join(d, "uhd_rfsoc_daemon.py")
        with open(f, "w") as fh:
            fh.write("import time\ntime.sleep(60)\n")
        return f

    def test_only_the_daemon_of_this_checkout(self):
        fake = self.fake(os.path.join(self.tmp, "mine", "rfsoc", "server"))
        other = self.fake(os.path.join(self.tmp, "other", "rfsoc", "server"))
        daemon = self.spawn([sys.executable, fake, "--allow-unlocked", "--log", "x.log"])
        # interpreter options before the script
        unit = self.spawn([sys.executable, "-u", fake])
        opts = self.spawn([sys.executable, "-X", "dev", "-W", "ignore", "-B", fake, "--log", "y.log"])
        # start's form: sudo env ... setsid nohup <python> <abs path>/uhd_rfsoc_daemon.py ...
        # (the wrappers exec down to the interpreter, which is matched; a
        # wrapper still waiting, here a shell that has not exec'd, is not)
        chain = self.spawn(["env", "X=1", "setsid", "nohup", sys.executable, fake, "--allow-unlocked",
                            "--log", "z.log"])
        self.spawn(["bash", "-c", "sleep 60; true", "env", "setsid", "nohup", sys.executable, fake])
        # the caller's shell, with the name in its command line
        self.spawn(["bash", "-c", "sleep 60; : ./run_daemon.sh stop; python3 uhd_rfsoc_daemon.py"])
        # sudo / env in front of the interpreter (killing the interpreter ends them)
        self.spawn(["bash", "-c", "sleep 60; true", "sudo", "env", sys.executable, "uhd_rfsoc_daemon.py"])
        # an interpreter running something else with the name as a later argument
        self.spawn([sys.executable, "-c", "import time; time.sleep(60)", "uhd_rfsoc_daemon.py"])
        self.spawn([sys.executable, "-W", "uhd_rfsoc_daemon.py", "-c", "import time; time.sleep(60)"])
        # ANOTHER checkout's daemon, and the systemd unit's form (relative, its own cwd)
        theirs = self.spawn([sys.executable, other, "--allow-unlocked"])
        systemd = self.spawn([sys.executable, "-u", "uhd_rfsoc_daemon.py"], cwd=os.path.dirname(other))
        time.sleep(0.3)
        mine = {p.pid for p in self.procs}
        self.assertEqual(pids_of_script(fake) & mine, {daemon, unit, opts, chain})
        self.assertEqual(pids_of_script(other) & mine, {theirs})
        every = {p: s for p, s in all_daemons(fake).items() if p in mine}
        self.assertEqual(set(every), {daemon, unit, opts, chain, theirs, systemd})
        self.assertEqual((every[theirs], every[systemd]), (other, "uhd_rfsoc_daemon.py"))


class Script(unittest.TestCase):
    def test_log_and_pid_file_are_this_checkouts(self):
        with open(SCRIPT) as f:
            s = f.read()
        self.assertIn('LOG=${UHD_DAEMON_LOG:-/tmp/uhd_daemon$TAG.log}', s)
        self.assertIn('PIDFILE=$ROOT/.run_daemon.pid', s)
        self.assertNotIn("LOG=/tmp/uhd_daemon.log", s)
        self.assertIn('"$PY" "$SCRIPT"', s)                 # started by the absolute path pids() matches
        self.assertNotIn("uhd_rfsoc_daemon.py \\", s)


if __name__ == "__main__":
    unittest.main()
