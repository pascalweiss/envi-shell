#!/usr/bin/env python3
"""Black-box tests for bw-run, with stand-ins for everything that could reach a person.

    python3 integrations/bitwarden/test/test_bw_run.py

`bw`, `swift` (the Touch ID helper) and `uname` are stand-ins that come first on the PATH and
log each call, and every test has its own runtime directory, so its own socket, PID file and
lock. No test touches the real vault, the real agent or the screen. The line `swift get` in the
log stands for one Touch ID sheet, `bw unlock-prompt` for one password prompt.
"""
import concurrent.futures
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
BITWARDEN = os.path.dirname(HERE)
LAUNCHER = os.path.join(BITWARDEN, "..", "..", "executables", "bin", "bw-run")
# Another agent script can be named here, to test bw-run against an agent of an older version.
FIRST_AGENT = os.environ.get("BW_TEST_AGENT", os.path.join(BITWARDEN, "secret-agent.py"))

SECRET, MASTER, ACCOUNT = "stand-in-secret", "stand-in-master", "stand-in@example.invalid"
LOCKED = 77

BW = f"""#!/bin/bash
case "$1" in
  status) echo '{{"status":"locked","userEmail":"{ACCOUNT}"}}' ;;
  unlock)
    if [ "$2" = --passwordenv ]; then
      echo "bw unlock-env" >> "$FAKE_LOG"; pw=$BW_MASTER_PW
    else
      stty -echo </dev/tty; echo "bw unlock-prompt" >> "$FAKE_LOG"; read -r pw </dev/tty
    fi
    [ "$pw" = "{MASTER}" ] || exit 1
    echo session ;;
  list) echo '[{{"name":"item","id":"1","login":{{"password":"{SECRET}"}}}}]' ;;
esac
"""
SWIFT = f"""#!/bin/bash
echo "swift $2" >> "$FAKE_LOG"
[ "$2" = get ] || exit 0
sleep "$FAKE_SHEET_SECONDS"
[ "$FAKE_TOUCH" = accepted ] || exit 3
printf '%s' "{MASTER}"
"""
ON_A_TERMINAL = ("import os, pty, sys; "
                 "sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))")
SHOW_LENGTH = ["bash", "-c", 'echo "length ${#X_TOKEN}"']
RAN = f"length {len(SECRET)}"


class BwRun(unittest.TestCase):
    def setUp(self):
        # Short, because the path of a unix socket may have about 104 characters only.
        self.dir = tempfile.mkdtemp(prefix="bwt", dir="/tmp")
        self.addCleanup(self.clean_up)
        self.log = os.path.join(self.dir, "log")
        self.runtime = os.path.join(self.dir, "run")
        self.sock = os.path.join(self.runtime, ".bw-secret-agent.sock")
        self.pid_file = os.path.join(self.runtime, ".bw-secret-agent.pid")
        os.mkdir(self.runtime)
        os.mkdir(os.path.join(self.dir, "bin"))
        for name, text in (("bw", BW), ("swift", SWIFT), ("uname", "#!/bin/bash\necho Darwin\n")):
            path = os.path.join(self.dir, "bin", name)
            with open(path, "w") as f:
                f.write(text)
            os.chmod(path, 0o755)
        with open(os.path.join(self.dir, "bw-env"), "w") as f:
            f.write("X_TOKEN=password:item\n")
        open(self.log, "w").close()
        self.env = {
            **os.environ,
            "PATH": os.path.join(self.dir, "bin") + ":" + os.environ["PATH"],
            "ENVI_HOME": os.path.normpath(os.path.join(BITWARDEN, "..", "..")),
            "XDG_RUNTIME_DIR": self.runtime, "BW_ENV_FILE": os.path.join(self.dir, "bw-env"),
            "BW_SECRET_AGENT_TTL": "60", "BW_TOUCHID_ENABLED": "auto",
            "BW_TOUCHID_HEADLESS": "true", "BW_TOUCHID_TIMEOUT": "30", "BW_UNLOCK_WAIT": "30",
            "FAKE_LOG": self.log, "FAKE_TOUCH": "accepted", "FAKE_SHEET_SECONDS": "0",
        }

    def agents(self):
        out = subprocess.run(["pgrep", "-f", f"secret-agent.py {self.sock}"],
                             capture_output=True, text=True).stdout
        return [int(pid) for pid in out.split()]

    def clean_up(self):
        for pid in self.agents():
            os.kill(pid, signal.SIGKILL)
        shutil.rmtree(self.dir)

    def run_it(self, *args, typed=None, **env):
        """Run bw-run without a terminal, or on one of its own when `typed` is given.

        The text is typed once the password prompt is there, which has then switched the echo off.
        """
        prompts = self.count("bw unlock-prompt")
        command = [LAUNCHER, *args]
        if typed is not None:
            command = [sys.executable, "-c", ON_A_TERMINAL, *command]
        p = subprocess.Popen(command, env={**self.env, **env}, text=True, start_new_session=True,
                             stdin=subprocess.DEVNULL if typed is None else subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if typed:
            self.wait_for(lambda: self.count("bw unlock-prompt") > prompts, "no password prompt")
            p.stdin.write(typed)
            p.stdin.flush()  # left open: its end would end the terminal too
        try:
            p.wait(timeout=40)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
            self.fail(f"bw-run {args} did not end")
        out, err = p.stdout.read(), p.stderr.read()
        for stream in (p.stdin, p.stdout, p.stderr):
            if stream:
                stream.close()
        for private in (SECRET, MASTER, ACCOUNT):
            self.assertNotIn(private, out + err)
        return p.returncode, out, err

    def count(self, line):
        with open(self.log) as f:
            return f.read().splitlines().count(line)

    def assertNoDialog(self):
        self.assertEqual((self.count("swift get"), self.count("bw unlock-prompt")), (0, 0))

    def start_agent(self, script=FIRST_AGENT):
        subprocess.run([sys.executable, script, self.sock, self.pid_file, "60"],
                       input=f'{{"X_TOKEN": "{SECRET}"}}', text=True, check=True,
                       stdout=subprocess.DEVNULL)
        with open(self.pid_file) as f:
            return int(f.read())

    def wait_for(self, condition, what):
        deadline = time.monotonic() + 15
        while not condition():
            self.assertLess(time.monotonic(), deadline, what)
            time.sleep(0.05)

    # Help and unknown options

    def test_help_opens_no_dialog(self):
        for locked in (True, False):
            if not locked:
                self.start_agent()
            for args in (["--help"], ["-h"], ["--password", "--help"]):
                code, out, _ = self.run_it(*args)
                self.assertEqual(code, 0)
                self.assertTrue(out.startswith("Usage: bw-run"))
        self.assertNoDialog()

    def test_an_unknown_option_is_an_error_and_never_a_command(self):
        for locked in (True, False):
            if not locked:
                self.start_agent()
            for args in (["--hlep"], ["-x", "true"], ["--password", "--nope"], ["--", "--nope"],
                         ["--if-unlocked", "--password", "true"]):
                code, out, err = self.run_it(*args)
                self.assertEqual((code, out), (2, ""), args)
                self.assertIn("Usage: bw-run", err)
        self.assertNoDialog()

    def test_without_a_command_it_prints_the_usage(self):
        for args in ([], ["--password"], ["--if-unlocked"]):
            code, out, _ = self.run_it(*args)
            self.assertEqual(code, 1)
            self.assertIn("Usage: bw-run", out)
        self.assertNoDialog()

    # State

    def test_the_state_is_an_exit_code(self):
        self.assertEqual(self.run_it("--is-unlocked"), (1, "locked\n", ""))
        self.assertEqual(self.run_it("--agent-status"), (0, "Agent not running\n", ""))
        self.start_agent()
        started = time.monotonic()
        self.assertEqual(self.run_it("--is-unlocked"), (0, "unlocked\n", ""))
        self.assertLess(time.monotonic() - started, 1)
        code, out, _ = self.run_it("--agent-status")
        self.assertEqual(code, 0)
        self.assertRegex(out, r"^Agent running \(PID \d+, socket ")
        self.assertNoDialog()

    def test_a_foreign_process_with_the_recorded_pid_is_no_agent(self):
        pid = self.start_agent()
        os.kill(pid, signal.SIGKILL)  # leaves socket and PID file behind
        with open(self.pid_file, "w") as f:
            f.write(str(os.getpid()))
        self.assertEqual(self.run_it("--is-unlocked")[0], 1)

    # Only if unlocked

    def test_if_unlocked_refuses_while_locked(self):
        started = time.monotonic()
        code, out, err = self.run_it("--if-unlocked", "echo", "ran")
        self.assertLess(time.monotonic() - started, 1)
        self.assertEqual((code, out), (LOCKED, ""))
        self.assertIn("bw-run true", err)
        self.assertIn("bw-run --password true", err)
        self.assertNoDialog()

    def test_if_unlocked_runs_the_command_and_keeps_its_exit_code(self):
        self.start_agent()
        code, out, _ = self.run_it("--if-unlocked", *SHOW_LENGTH)
        self.assertEqual((code, out), (0, RAN + "\n"))
        self.assertEqual(self.run_it("--if-unlocked", "bash", "-c", "exit 5")[0], 5)
        # A tool that calls bw-run itself is covered by the outer call.
        self.assertEqual(self.run_it("--if-unlocked", LAUNCHER, *SHOW_LENGTH)[1], RAN + "\n")
        self.assertNoDialog()

    # A wanted unlock

    def test_unlock_by_touch_id_without_a_terminal(self):
        self.assertEqual(self.run_it(*SHOW_LENGTH)[:2], (0, RAN + "\n"))
        self.assertEqual(self.run_it("--", *SHOW_LENGTH)[:2], (0, RAN + "\n"))
        self.assertEqual((self.count("swift get"), self.count("bw unlock-prompt")), (1, 0))

    def test_unlock_by_touch_id_on_a_terminal(self):
        code, out, _ = self.run_it(*SHOW_LENGTH, typed="", FAKE_SHEET_SECONDS="0.5")
        self.assertEqual(code, 0, out)
        self.assertIn(RAN, out)
        self.assertEqual((self.count("swift get"), self.count("bw unlock-prompt")), (1, 0))

    def test_unlock_by_password_on_a_terminal(self):
        code, out, _ = self.run_it("--password", *SHOW_LENGTH, typed=MASTER + "\n")
        self.assertEqual(code, 0, out)
        self.assertIn(RAN, out)
        self.assertEqual((self.count("swift get"), self.count("bw unlock-prompt")), (0, 1))

    def test_a_wrong_password_is_an_error(self):
        code, out, _ = self.run_it("--password", "true", typed="wrong\n")
        self.assertEqual(code, 1)
        self.assertIn("bw unlock failed", out)

    def test_without_a_terminal_no_password_prompt_is_started(self):
        for args, env in ((["true"], {"BW_TOUCHID_HEADLESS": "false"}),
                          (["true"], {"BW_TOUCHID_ENABLED": "false"}),
                          (["true"], {"FAKE_TOUCH": "refused"}),
                          (["--password", "true"], {})):
            code, _, err = self.run_it(*args, **env)
            self.assertEqual(code, LOCKED, err)
            self.assertIn("bw-run --password true", err)
        self.assertEqual(self.count("bw unlock-prompt"), 0)

    # Several callers at once

    def test_parallel_callers_share_one_dialog(self):
        with concurrent.futures.ThreadPoolExecutor(8) as pool:
            runs = [pool.submit(self.run_it, *SHOW_LENGTH, FAKE_SHEET_SECONDS="1") for _ in range(8)]
        for run in runs:
            self.assertEqual(run.result()[:2], (0, RAN + "\n"), run.result()[2])
        self.assertEqual(self.count("swift get"), 1)
        self.assertEqual(len(self.agents()), 1)

    def test_a_refused_dialog_is_not_repeated_for_the_waiting_callers(self):
        env = {"FAKE_SHEET_SECONDS": "2", "FAKE_TOUCH": "refused"}
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            first = pool.submit(self.run_it, "true", **env)
            self.wait_for(lambda: self.count("swift get") == 1, "no sheet")
            others = [pool.submit(self.run_it, "true", **env) for _ in range(3)]
        self.assertEqual([r.result()[0] for r in [first, *others]], [LOCKED] * 4)
        self.assertEqual(self.count("swift get"), 1)
        # The lock is free again: the next wanted unlock works.
        self.assertEqual(self.run_it("true")[0], 0)

    def test_a_waiting_caller_gives_up_after_the_limit(self):
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            first = pool.submit(self.run_it, "true", FAKE_SHEET_SECONDS="4")
            self.wait_for(lambda: self.count("swift get") == 1, "no sheet")
            self.assertEqual(self.run_it("true", BW_UNLOCK_WAIT="0.5")[0], LOCKED)
        self.assertEqual(first.result()[0], 0)
        self.assertEqual(self.count("swift get"), 1)

    def test_a_password_does_not_wait_for_an_open_sheet(self):
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            first = pool.submit(self.run_it, *SHOW_LENGTH, FAKE_SHEET_SECONDS="6")
            self.wait_for(lambda: self.count("swift get") == 1, "no sheet")
            started = time.monotonic()
            code, out, _ = self.run_it("--password", *SHOW_LENGTH, typed=MASTER + "\n")
            self.assertEqual(code, 0, out)
            self.assertLess(time.monotonic() - started, 5)
            self.assertFalse(first.done())
        self.assertEqual(first.result()[:2], (0, RAN + "\n"))
        self.assertEqual(len(self.agents()), 1)

    def test_the_lock_is_not_inherited_by_agent_or_command(self):
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            slow = pool.submit(self.run_it, "sleep", "4")
            self.wait_for(lambda: self.run_it("--is-unlocked")[0] == 0, "not unlocked")
            self.run_it("--stop-agent")
            started = time.monotonic()
            self.assertEqual(self.run_it("true")[0], 0)
            self.assertLess(time.monotonic() - started, 3)
        self.assertEqual(slow.result()[0], 0)

    # The agent

    def test_the_agent_survives_clients_that_hang_up(self):
        self.start_agent(os.path.join(BITWARDEN, "secret-agent.py"))
        for _ in range(20):
            client = socket.socket(socket.AF_UNIX)
            client.connect(self.sock)
            client.close()
        self.assertEqual(self.run_it("--if-unlocked", *SHOW_LENGTH)[1], RAN + "\n")

    def test_a_replaced_agent_leaves_the_files_of_the_new_one(self):
        agent = os.path.join(BITWARDEN, "secret-agent.py")
        old, new = self.start_agent(agent), self.start_agent(agent)
        os.kill(old, signal.SIGTERM)
        self.wait_for(lambda: self.agents() == [new], "the old agent did not end")
        self.assertEqual(self.run_it("--if-unlocked", *SHOW_LENGTH)[1], RAN + "\n")

    def test_stop_agent_locks(self):
        self.start_agent()
        self.assertEqual(self.run_it("--stop-agent")[0], 0)
        self.assertEqual(self.run_it("--is-unlocked")[0], 1)
        self.assertEqual([f for f in os.listdir(self.runtime) if not re.search(r"\.lock$", f)], [])


if __name__ == "__main__":
    unittest.main()
