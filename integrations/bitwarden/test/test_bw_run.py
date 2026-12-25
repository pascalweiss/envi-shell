#!/usr/bin/env python3
"""Black-box tests for bw-run, with stand-ins for everything that could reach a person.

    python3 integrations/bitwarden/test/test_bw_run.py

`bw`, `swift` (the Touch ID helper) and `uname` are stand-ins that come first on the PATH and
log each call, and every test has its own runtime directory, so its own socket, PID file and
lock. No test touches the real vault, the real agent or the screen. The line `swift get` in the
log stands for one Touch ID sheet, `bw unlock-prompt` for one password prompt.
"""
import concurrent.futures
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
BITWARDEN = os.path.dirname(HERE)
LAUNCHER = os.path.join(BITWARDEN, "..", "..", "executables", "bin", "bw-run")
# Another agent script can be named here, to test bw-run against an agent of an older version.
FIRST_AGENT = os.environ.get("BW_TEST_AGENT", os.path.join(BITWARDEN, "secret-agent.py"))

SECRET, MASTER, ACCOUNT = "stand-in-secret", "stand-in-master", "stand-in@example.invalid"
SESSION, CODE = "stand-in-session", "stand-in-code"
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
    echo "{SESSION}" ;;
  sync) ;;
  list) [ "$BW_SESSION" = "{SESSION}" ] && cat "$FAKE_VAULT" ;;
  get) [ "$BW_SESSION" = "{SESSION}" ] && echo "{CODE}" ;;
esac
"""
SWIFT = f"""#!/bin/bash
echo "swift $2" >> "$FAKE_LOG"
[ "$2" = get ] || exit 0
until [ -e "$FAKE_SHEET_ANSWERED" ]; do sleep 0.1; done
[ "$FAKE_TOUCH" = accepted ] || exit 3
printf '%s' "$FAKE_STORED"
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
        for name, text in (("bw", BW), ("swift", SWIFT), ("uname", "#!/bin/bash\necho \"$FAKE_SYSTEM\"\n")):
            path = os.path.join(self.dir, "bin", name)
            with open(path, "w") as f:
                f.write(text)
            os.chmod(path, 0o755)
        self.fill_vault({"X_TOKEN": SECRET})
        open(self.log, "w").close()
        self.env = {
            **os.environ,
            "PATH": os.path.join(self.dir, "bin") + ":" + os.environ["PATH"],
            "ENVI_HOME": os.path.normpath(os.path.join(BITWARDEN, "..", "..")),
            "XDG_RUNTIME_DIR": self.runtime, "BW_ENV_FILE": os.path.join(self.dir, "bw-env"),
            "BW_SECRET_AGENT_TTL": "60", "BW_TOUCHID_ENABLED": "auto",
            "BW_TOUCHID_HEADLESS": "true", "BW_TOUCHID_TIMEOUT": "30", "BW_UNLOCK_WAIT": "30",
            "FAKE_VAULT": os.path.join(self.dir, "vault.json"), "FAKE_LOG": self.log, "FAKE_TOUCH": "accepted", "FAKE_SYSTEM": "Darwin", "FAKE_STORED": MASTER,
            # The sheet stays open until this file exists. By default it is answered at once.
            "FAKE_SHEET_ANSWERED": self.dir,
        }

    def fill_vault(self, values, more_references=""):
        """One vault item and one line in bw-env for each variable."""
        with open(os.path.join(self.dir, "vault.json"), "w") as f:
            json.dump([{"name": f"item {name}", "id": name, "login": {"password": value}}
                       for name, value in values.items()], f)
        with open(os.path.join(self.dir, "bw-env"), "w") as f:
            f.write("".join(f"{name}=password:item {name}\n" for name in values) + more_references)

    def agents(self):
        out = subprocess.run(["pgrep", "-f", f"secret-agent.py {self.sock}"],
                             capture_output=True, text=True).stdout
        return [int(pid) for pid in out.split()]

    def clean_up(self):
        for pid in self.agents():
            os.kill(pid, signal.SIGKILL)
        shutil.rmtree(self.dir)

    def open_sheet(self):
        """The environment of a sheet that stays open, and a function that lets it be answered."""
        answered = os.path.join(self.dir, "answered")
        return {"FAKE_SHEET_ANSWERED": answered}, lambda: open(answered, "w").close()

    def run_it(self, *args, typed=None, type_after=None, **env):
        """Run bw-run without a terminal, or on one of its own when `typed` is given.

        The text is typed once the password prompt is there, which has then switched the echo off,
        and not before the event `type_after`.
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
            if type_after:
                type_after.wait(30)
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
        for private in (SECRET, MASTER, ACCOUNT, SESSION, CODE):
            self.assertNotIn(private, out + err)
        return p.returncode, out, err

    def fastest(self, *args):
        """The best of a few runs, so that a busy machine does not fail the test."""
        times = []
        for _ in range(5):
            started = time.monotonic()
            self.run_it(*args)
            times.append(time.monotonic() - started)
        return min(times)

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
        self.assertEqual(self.run_it("--is-unlocked"), (0, "unlocked\n", ""))
        self.assertLess(self.fastest("--is-unlocked"), 1)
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
        self.assertLess(self.fastest("--if-unlocked", "true"), 1)
        code, out, err = self.run_it("--if-unlocked", "echo", "ran")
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
        # Also when the vault locks while the command runs.
        self.assertEqual(self.run_it("--if-unlocked", "bash", "-c",
                                     f'"{LAUNCHER}" --stop-agent; "{LAUNCHER}" true')[0], LOCKED)
        self.assertNoDialog()

    # A wanted unlock

    def test_unlock_by_touch_id_without_a_terminal(self):
        self.assertEqual(self.run_it(*SHOW_LENGTH)[:2], (0, RAN + "\n"))
        self.assertEqual(self.run_it("--", *SHOW_LENGTH)[:2], (0, RAN + "\n"))
        self.assertEqual((self.count("swift get"), self.count("bw unlock-prompt")), (1, 0))

    def test_unlock_by_touch_id_on_a_terminal(self):
        code, out, _ = self.run_it(*SHOW_LENGTH, typed="")
        self.assertEqual(code, 0, out)
        self.assertIn(RAN, out)
        self.assertEqual((self.count("swift get"), self.count("bw unlock-prompt")), (1, 0))

    def test_unlock_by_password_on_a_terminal(self):
        code, out, _ = self.run_it("--password", *SHOW_LENGTH, typed=MASTER + "\n")
        self.assertEqual(code, 0, out)
        self.assertIn(RAN, out)
        self.assertEqual((self.count("swift get"), self.count("bw unlock-prompt")), (0, 1))

    def test_linux_asks_for_the_password_and_never_for_touch_id(self):
        code, _, err = self.run_it("true", FAKE_SYSTEM="Linux")
        self.assertEqual(code, LOCKED, err)
        code, out, _ = self.run_it(*SHOW_LENGTH, typed=MASTER + "\n", FAKE_SYSTEM="Linux")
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

    def test_a_stored_password_that_is_no_longer_valid(self):
        code, _, err = self.run_it("true", FAKE_STORED="old")
        self.assertEqual(code, LOCKED)
        self.assertIn("bw-run --setup-touchid", err)
        self.assertIn("bw-run --password true", err)
        self.assertNotIn("bw-run true", err)
        self.assertNotIn("no fingerprint", err)

    def test_an_unusable_lock_is_an_error_of_its_own(self):
        code, _, err = self.run_it("true", BW_UNLOCK_WAIT="2m")
        self.assertEqual(code, 1)
        self.assertIn("BW_UNLOCK_WAIT", err)
        os.mkdir(os.path.join(self.runtime, ".bw-secret-agent.lock"))
        code, _, err = self.run_it("true")
        self.assertEqual(code, 1)
        self.assertIn("lock file", err)
        self.assertNoDialog()

    # The values

    def test_values_arrive_unchanged(self):
        values = {
            "QUOTES": """a'b"c`d$HOME\\n\\$(id)""", "EQUALS": "=a==b=c", "PADDED": "YWJj==", "ONE_PAD": "YWI=",
            "UMLAUT": "\u00e4\u00f6\u00fc \u20ac \u65e5\u672c \U0001f511", "SPACES": "  a  b\t ", "DASH": "-n", "STAR": "* ?",
            "LINES": "first\nSECOND=2\n\nlast line", "CARRIAGE": "a\r\nb",
            "FINAL": "key\n",
        }
        self.fill_vault(values)
        out_dir = os.path.join(self.dir, "out")
        os.mkdir(out_dir)
        write = "".join(f'printf %s "${name}" > {out_dir}/{name}; ' for name in values)
        write += f'echo "${{SECOND-unset}}" > {out_dir}/leftover'
        for locale in ("en_US.UTF-8", "C"):
            code, _, err = self.run_it("bash", "-c", write, LC_ALL=locale)
            self.assertEqual(code, 0, err)
            self.assertNotIn("invalid env var", err)
            for name, value in values.items():
                with self.subTest(name, locale=locale), open(os.path.join(out_dir, name), "rb") as f:
                    self.assertEqual(f.read(), value.rstrip("\n").encode())
            with open(os.path.join(out_dir, "leftover")) as f:
                self.assertEqual(f.read(), "unset\n")
            self.run_it("--stop-agent")

    def test_no_secret_is_in_the_arguments_of_a_child_process(self):
        # The PATH holds nothing but wrappers that record their arguments, so a command that
        # is not watched is not found, and the test fails.
        self.fill_vault({"X_TOKEN": SECRET, "LINES": f"one\n{SECRET}"}, "X_CODE=totp:item X_TOKEN\n")
        watched, record = os.path.join(self.dir, "watched"), os.path.join(self.dir, "arguments")
        os.mkdir(watched)
        # rm starts nothing itself, and may be a guard that looks for the real one on the PATH.
        paths = {"rm": f'PATH="{self.env["PATH"]}"'}
        for name in ("bash", "cat", "dirname", "ps", "python3", "rm", "sleep", "stty", "bw", "swift", "uname"):
            path = os.path.join(watched, name)
            with open(path, "w") as f:
                f.write(f"""#!/bin/bash
printf '%s\\n' "{name} $*" >> "{record}"
{paths.get(name, "")} exec "{shutil.which(name, path=self.env["PATH"])}" "$@"
""")
            os.chmod(path, 0o755)
        show = ["bash", "-c", 'echo "lengths ${#X_TOKEN} ${#LINES} ${#X_CODE}"']
        lengths = f"lengths {len(SECRET)} {len(SECRET) + 4} {len(CODE)}"
        for args, typed in ((show, None), (["--if-unlocked", *show], None), (["--password", *show], MASTER + "\n")):
            code, out, err = self.run_it(*args, typed=typed, PATH=watched)
            self.assertEqual(code, 0, out + err)
            self.assertIn(lengths, out)
            if args[0] == "--if-unlocked":
                self.assertEqual(self.run_it("--is-unlocked", PATH=watched)[0], 0)
                self.assertEqual(self.run_it("--stop-agent", PATH=watched)[0], 0)
        with open(record) as f:
            arguments = f.read()
        for expected in ("bw unlock", "bw list", "bw get totp", "swift ", "secret-agent.py --query"):
            self.assertIn(expected, arguments)
        for private in (SECRET, MASTER, SESSION, CODE):
            self.assertNotIn(private, arguments)

    # Several callers at once

    def test_parallel_callers_share_one_dialog(self):
        sheet, answer = self.open_sheet()
        with concurrent.futures.ThreadPoolExecutor(8) as pool:
            runs = [pool.submit(self.run_it, *SHOW_LENGTH, **sheet) for _ in range(8)]
            self.wait_for(lambda: self.count("swift get") == 1, "no sheet")
            time.sleep(1)  # time for the others to reach the lock
            answer()
        for run in runs:
            self.assertEqual(run.result()[:2], (0, RAN + "\n"), run.result()[2])
        self.assertEqual(self.count("swift get"), 1)
        self.assertEqual(len(self.agents()), 1)

    def test_a_refused_dialog_is_not_repeated_for_the_waiting_callers(self):
        sheet, answer = self.open_sheet()
        env = {**sheet, "FAKE_TOUCH": "refused"}
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            first = pool.submit(self.run_it, "true", **env)
            self.wait_for(lambda: self.count("swift get") == 1, "no sheet")
            others = [pool.submit(self.run_it, "true", **env) for _ in range(3)]
            time.sleep(1.5)  # time for the others to reach the lock
            answer()
        self.assertEqual([r.result()[0] for r in [first, *others]], [LOCKED] * 4)
        self.assertEqual(self.count("swift get"), 1)
        # The lock is free again: the next wanted unlock works.
        self.assertEqual(self.run_it("true")[0], 0)

    def test_a_waiting_caller_gives_up_after_the_limit(self):
        sheet, answer = self.open_sheet()
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            first = pool.submit(self.run_it, "true", **sheet)
            self.wait_for(lambda: self.count("swift get") == 1, "no sheet")
            code = self.run_it("true", BW_UNLOCK_WAIT="1")[0]
            answer()
            self.assertEqual(code, LOCKED)
        self.assertEqual(first.result()[0], 0)
        self.assertEqual(self.count("swift get"), 1)

    def test_a_password_does_not_wait_for_an_open_sheet(self):
        sheet, answer = self.open_sheet()
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            first = pool.submit(self.run_it, *SHOW_LENGTH, **sheet)
            self.wait_for(lambda: self.count("swift get") == 1, "no sheet")
            waiting = pool.submit(self.run_it, *SHOW_LENGTH)
            try:
                code, out, _ = self.run_it("--password", *SHOW_LENGTH, typed=MASTER + "\n")
                self.assertEqual(code, 0, out)
                # The sheet is still open, but whoever waited uses the unlocked vault.
                self.assertEqual(waiting.result(20)[:2], (0, RAN + "\n"))
                self.assertFalse(first.done())
            finally:
                answer()
        self.assertEqual(first.result()[:2], (0, RAN + "\n"))
        self.assertEqual(self.count("swift get"), 1)
        self.assertEqual(len(self.agents()), 1)

    def test_a_password_prompt_left_open_does_not_block_the_others(self):
        for args in (["true"], ["--password", "true"]):
            typing, prompts = threading.Event(), self.count("bw unlock-prompt")
            with concurrent.futures.ThreadPoolExecutor(1) as pool:
                forgotten = pool.submit(self.run_it, *args, typed=MASTER + "\n", type_after=typing,
                                        FAKE_TOUCH="refused")
                try:
                    self.wait_for(lambda: self.count("bw unlock-prompt") > prompts, "no prompt")
                    self.assertEqual(self.run_it(*SHOW_LENGTH)[:2], (0, RAN + "\n"))
                finally:
                    typing.set()
            self.assertEqual(forgotten.result()[0], 0, forgotten.result()[1])
            self.assertEqual(len(self.agents()), 1)
            self.run_it("--stop-agent")

    def test_the_lock_is_not_inherited_by_agent_or_command(self):
        running, end = os.path.join(self.dir, "running"), os.path.join(self.dir, "end")
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            slow = pool.submit(self.run_it, "bash", "-c",
                               f"touch {running}; until [ -e {end} ]; do sleep 0.1; done")
            self.wait_for(lambda: os.path.exists(running), "the command did not start")
            os.unlink(self.sock)  # locked again, while the agent and the command still run
            code = self.run_it("true", BW_UNLOCK_WAIT="1")[0]
            open(end, "w").close()
            self.assertEqual(code, 0)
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

    def test_stop_agent_ends_no_foreign_process(self):
        other_socket = os.path.join(self.dir, "other.sock")
        other_pid_file = os.path.join(self.dir, "other.pid")
        subprocess.run([sys.executable, FIRST_AGENT, other_socket, other_pid_file, "60"], input="{}",
                       text=True, check=True, stdout=subprocess.DEVNULL)
        with open(other_pid_file) as f:
            other_agent = int(f.read())
        self.addCleanup(os.kill, other_agent, signal.SIGKILL)
        bystander = subprocess.Popen(["sleep", "60"])
        self.addCleanup(bystander.wait)
        self.addCleanup(bystander.kill)
        for pid in (bystander.pid, other_agent):
            os.kill(self.start_agent(), signal.SIGKILL)
            with open(self.pid_file, "w") as f:
                f.write(str(pid))
            self.assertEqual(self.run_it("--stop-agent")[:2], (0, "Agent was not running\n"))
            time.sleep(0.2)
            os.kill(other_agent, 0)
            self.assertIsNone(bystander.poll())
            self.assertFalse(os.path.exists(self.sock) or os.path.exists(self.pid_file))


if __name__ == "__main__":
    unittest.main()
