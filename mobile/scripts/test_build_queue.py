"""Exercise real queue clients across Git worktrees without Xcode or a host build slot."""

import fcntl
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

from build_queue import wait


class MobileQueue(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.repo = root / "app"
        self.other = root / "other"
        self.events = root / "events"
        self.hold = root / "hold"
        self.events.touch()
        scripts = self.repo / "mobile/scripts"
        scripts.mkdir(parents=True)
        for name in ("build-ios.sh", "build_queue.py"):
            shutil.copy2(Path(__file__).with_name(name), scripts)
        project = self.repo / "mobile/Buddies.xcodeproj"
        project.mkdir()
        (project / "project.pbxproj").touch()

        # Keep the real machine's scheduler, signing settings and Git hooks out of the fixture.
        tools = root / "developer/usr/bin"
        tools.mkdir(parents=True)
        home_bin = root / ".local/bin"
        home_bin.mkdir(parents=True)
        self.env = dict(
            HOME=str(root), CI="1", UV_PYTHON=sys.executable,
            PATH=f"{tools}:{home_bin}:{Path(sys.executable).parent}:{os.environ['PATH']}",
            GIT_CONFIG_NOSYSTEM="1",
            GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT="0",
        )
        self.tool(home_bin / "agent-build", """echo slot >> "$HOME/events"
while [[ "$1" != -- ]]; do shift; done
shift
export AGENT_BUILD_CPU_CORES=2 AGENT_BUILD_HELD="$$:heavy"
exec "$@"
""")
        # /usr/bin/git on macOS also goes through xcrun. Give only the
        # build worker our fake developer directory, after Git has run.
        self.tool(tools / "xcode-select", 'echo "$HOME/developer"')
        self.tool(tools / "xcodebuild", """if [[ "$1" == -version ]]; then exit 0; fi
echo "xcodebuild $*" >> "$HOME/events"
""")
        self.tool(tools / "swift", """echo "swift $*" >> "$HOME/events"
if [[ -f "$HOME/hold" && "$*" == "test -j 2" ]]; then
  while [[ -f "$HOME/hold" && $SECONDS -lt 30 ]]; do sleep .05; done
  exit 17
fi
""")

        def git(*args):
            return subprocess.check_output(["git", *args], env=self.env, cwd=self.repo, text=True).strip()

        git("init", "-q")
        git("add", "mobile")
        git("-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")
        git("worktree", "add", "-q", "--detach", str(self.other), "HEAD")
        self.sha = git("rev-parse", "HEAD")[:7]

    @staticmethod
    def tool(path, body):
        path.write_text("#!/bin/bash\nset -eu\n" + body)
        path.chmod(0o755)

    def start(self, checkout, *args, **env):
        log = self.events.parent / f"{time.monotonic_ns()}.log"
        with log.open("w") as output:
            p = subprocess.Popen(
                ["bash", "mobile/scripts/build-ios.sh", *args], cwd=checkout, env={**self.env, **env},
                stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
            )
        self.addCleanup(self.kill, p)
        return p, log

    @staticmethod
    def kill(p):
        if p.poll() is None:
            os.killpg(p.pid, signal.SIGKILL)
            p.wait(timeout=5)

    def expect(self, client, code=0):
        p, log = client
        self.assertEqual(p.wait(timeout=15), code, log.read_text())
        return log.read_text()

    def until(self, client, marker, *, events=False):
        p, log = client
        target = self.events if events else log
        end = time.monotonic() + 15
        while time.monotonic() < end and p.poll() is None:
            if marker in target.read_text():
                return
            time.sleep(.025)
        self.fail(f"Missing {marker!r}. Client output {log.read_text()!r}. Events {self.events.read_text()!r}")

    # Pattern: idempotency-keys (docs/patterns.md#idempotency-keys)
    # Four worktrees each compiled 389 FluidAudio files. An identical check must share even
    # a failure, and a different check must wait without occupying another agent-build slot.
    def test_fifo_and_join_across_worktrees(self):
        self.hold.touch()
        first = self.start(self.repo, "--test")
        self.until(first, "swift test", events=True)
        joined = self.start(self.other, "--test")
        self.until(joined, "Joined")
        cancelled = self.start(self.repo, "--filter", "Abandoned")
        self.until(cancelled, "Queued")
        filtered = self.start(self.other, "--filter", "FeedTests")
        self.until(filtered, "Queued")
        # A cancelled ticket between two live jobs cannot release the second job early.
        self.kill(cancelled[0])
        rc = self.start(self.repo, "--rc")
        self.until(rc, "Queued")
        status = self.expect(self.start(self.other, "--status"))
        self.assertIn("RC", status)
        self.assertIn("Pending", status)
        self.assertIn(self.sha, status)
        self.assertEqual(self.events.read_text().splitlines(), ["slot", "swift test -j 2"])
        self.hold.unlink()
        self.expect(first, 17)
        self.expect(joined, 17)
        self.expect(filtered)
        self.expect(rc)
        self.assertIn("passed", self.expect(self.start(self.other, "--status")))
        events = self.events.read_text().splitlines()
        self.assertEqual(events[:-1], [
            "slot", "swift test -j 2", "slot", "swift test -j 2 --filter FeedTests",
            "slot", "swift test -j 2 -c release", "slot",
        ])
        for arg in ("xcodebuild -jobs 2", "-configuration Release", "-sdk iphoneos", "CODE_SIGNING_ALLOWED=NO"):
            self.assertIn(arg, events[-1])

    def test_guard_dirty_candidate_and_inverted_lock_order(self):
        (self.repo / "mobile/Changed.swift").touch()
        for client in (
            self.start(self.repo, "--rc"),
            self.start(self.other, "--test", AGENT_BUILD_HELD=f"{os.getpid()}:heavy"),
        ):
            p, log = client
            self.assertNotEqual(p.wait(timeout=15), 0, log.read_text())
        self.assertEqual(self.events.read_text(), "")

    def test_release_completed_ticket(self):
        # An exclusive probe detects a retained reader without depending on kernel wake order.
        ticket = self.events.parent / "completed.job"
        ticket.write_text('{}\n17\n')
        with ticket.open() as reader, ticket.open("r+") as probe:
            ticket.unlink()
            self.assertEqual(wait(reader), 17)
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_killed_owner_does_not_stall_the_queue(self):
        self.hold.touch()
        first = self.start(self.repo, "--test")
        self.until(first, "swift test", events=True)
        second = self.start(self.other, "--filter", "Other")
        self.until(second, "Queued")
        self.kill(first[0])
        self.expect(second)
        self.assertEqual(self.events.read_text().count("slot"), 2)

    def test_queued_rc_rechecks_the_checkout(self):
        self.hold.touch()
        first = self.start(self.repo, "--test")
        self.until(first, "swift test", events=True)
        rc = self.start(self.other, "--rc")
        self.until(rc, "Queued")
        (self.other / "mobile/Changed.swift").touch()
        self.hold.unlink()
        self.expect(first, 17)
        self.expect(rc, 75)
        self.assertNotIn("release", self.events.read_text())
        self.assertIn("failed", self.expect(self.start(self.repo, "--status")))

    def test_ignored_settings_can_invalidate_a_candidate(self):
        self.hold.touch()
        first = self.start(self.repo, "--test")
        self.until(first, "swift test", events=True)
        local_config = self.other / "mobile/Config/Signing.xcconfig"
        local_config.parent.mkdir()
        (self.repo / ".git/info/exclude").write_text("Signing.xcconfig\n")
        rc = self.start(self.other, "--rc")
        self.until(rc, "Queued")
        local_config.write_text("OTHER_SWIFT_FLAGS = -DLOCAL\n")
        self.hold.unlink()
        self.expect(first, 17)
        self.expect(rc, 75)
        self.assertNotIn("release", self.events.read_text())

    def test_local_sim_products_keep_the_callers_relative_path(self):
        self.expect(self.start(self.other, "--sim", DERIVED_DATA_PATH="out/app",
                               BUDDIES_SIMULATOR_UDID="test-device"))
        self.assertTrue((self.other / "out/app").is_dir())
        self.assertIn("platform=iOS Simulator,id=test-device", self.events.read_text())


if __name__ == "__main__":
    unittest.main()
