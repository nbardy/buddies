"""One FIFO for the Buddies checkout and all its linked mobile worktrees."""

import contextlib
import fcntl
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time

MOBILE = Path(__file__).resolve().parents[1]


def git(*args):
    return subprocess.check_output(
        ["git", "--no-optional-locks", "-C", MOBILE, *args], text=True
    ).strip()


def say(message):
    print(f"[mobile] {message}", file=sys.stderr, flush=True)


def announce(message):
    say(message)
    if sys.platform == "darwin" and not os.getenv("CI"):
        # Only fixed text and a Git object ID reach AppleScript. A denied
        # desktop notification must never change a build's exit status.
        try:
            subprocess.run(
                ["/usr/bin/osascript", "-e", f'display notification "{message}" with title "Buddies iOS"'],
                check=True, timeout=4,
            )
        except (OSError, subprocess.SubprocessError) as error:
            say(f"Desktop notification unavailable ({error})")


def finish_rc(folder, job, outcome):
    message = f"RC {job['sha'][:10]} {outcome}"
    tmp = folder / "last.tmp"
    tmp.write_text(f"{message} at {time.strftime('%Y-%m-%d %H:%M:%S')}\n")
    tmp.replace(folder / "last")
    return message


@contextlib.contextmanager
def queue():
    folder = Path(git("rev-parse", "--path-format=absolute", "--git-common-dir")) / "mobile-builds"
    folder.mkdir(mode=0o700, exist_ok=True)
    with (folder / "lock").open("a") as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        jobs = {}
        for path in sorted(folder.glob("*.job")):
            with path.open() as ticket:
                # A kernel lock survives a dead client if its scheduler still runs.
                # Reap abandoned tickets without PID reuse or wall-clock timeouts.
                try:
                    fcntl.flock(ticket, fcntl.LOCK_SH | fcntl.LOCK_NB)
                except BlockingIOError:
                    jobs[path] = json.loads(ticket.readline())
                    continue
                line = ticket.readline()
                if line and line.endswith("\n"):
                    job = json.loads(line)
                    if job["rc"]:
                        finish_rc(folder, job, "interrupted")
                path.unlink()
        yield folder, jobs


def describe(job):
    return f"{job['label']}  {job['sha'][:10]}  {job['checkout']}"


def status():
    with queue() as (folder, jobs):
        if not jobs:
            print("Mobile build queue idle")
        for i, job in enumerate(jobs.values()):
            state = "Active (includes host wait)" if i == 0 else f"Pending #{i}"
            print(f"{state}  {describe(job)}  pid {job['pid']}")
        if (folder / "last").exists():
            print("Last", (folder / "last").read_text().strip())


def clean():
    return not git("status", "--porcelain", "--untracked-files=normal", "--", ".")


# Pattern: idempotency-keys (docs/patterns.md#idempotency-keys)
def verification_key(sha, args):
    # Share only an in-flight verdict. Never assume another checkout's build
    # products are present here, or run a signed/archive operation on its behalf.
    config = MOBILE / "Config/Signing.xcconfig"
    options = {k: os.getenv(k) for k in (
        "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS", "PATH", "DERIVED_DATA_PATH", "SWIFTFLAGS"
    )}
    digest = hashlib.sha256(json.dumps([sha, args, options]).encode())
    if config.is_file():
        digest.update(config.read_bytes())
    return digest.hexdigest()


def unchanged(key, args):
    if verification_key(git("rev-parse", "HEAD"), args) == key and clean():
        return True
    say("Mobile sources, settings or HEAD changed. Run the check again for this revision.")
    return False


def wait(ticket):
    # Pattern: wake-on-write (docs/patterns.md#wake-on-write)
    # macOS woke just one of six shared readers. Holding its lock while waiting
    # for an earlier reader deadlocked the queue. Guard: test_release_completed_ticket.
    with ticket:
        fcntl.flock(ticket, fcntl.LOCK_SH)
        ticket.readline()
        return int(ticket.readline() or 75)


# Pattern: one-write-path (docs/patterns.md#one-write-path)
def queued(label, action, *, args=None):
    if os.getenv("AGENT_BUILD_HELD"):
        raise SystemExit("Run the mobile command outside agent-build. The queue takes the host slot itself.")
    sha = git("rev-parse", "HEAD")
    rc = args == ["--rc"]
    key = verification_key(sha, args) if args and clean() else None
    if rc and not key:
        raise SystemExit("RC requires a clean mobile/ tree. Commit your mobile changes first.")
    job = dict(label=label, sha=sha, rc=rc, checkout=MOBILE.parent.name, pid=os.getpid(), key=key)
    with contextlib.ExitStack() as stack:
        with queue() as (folder, jobs):
            match = next((p for p, j in jobs.items() if key and j["key"] == key), None)
            if match:
                joined = stack.enter_context(match.open())
            else:
                # Retain every predecessor. If B dies while waiting for A, C
                # must still wait for A (test_build_queue.py).
                ahead = [stack.enter_context(p.open()) for p in jobs]
                seq = max([time.time_ns(), *(int(p.stem) + 1 for p in jobs)])
                path = folder / f"{seq:020d}.job"
                ticket = stack.enter_context(path.open("x+"))
                fcntl.flock(ticket, fcntl.LOCK_EX)
                ticket.write(json.dumps(job) + "\n")
                ticket.flush()
        if match:
            say(f"Joined {describe(jobs[match])}")
            code = wait(joined)
            say(f"Joined check finished with exit {code}")
            return code if code or unchanged(key, args) else 75

        code = 75
        try:
            say(f"Queued {describe(job)} ({len(ahead)} ahead)")
            if rc:
                announce(f"RC {sha[:10]} pending")
            for predecessor in ahead:
                wait(predecessor)
            say(f"Starting {describe(job)}")
            if key and not unchanged(key, args):
                return code
            result = action(ticket.fileno(), key or "")
            if result == 0 and key and not unchanged(key, args):
                return code
            code = result
            return code
        finally:
            with queue():
                ticket.write(f"{code}\n")
                ticket.flush()
                if rc:
                    message = finish_rc(folder, job, "passed" if not code else f"failed (exit {code})")
                path.unlink()
            ticket.close()
            if rc:
                announce(message)


def managed(lease, command, **kwargs):
    with subprocess.Popen(command, pass_fds=(lease,), **kwargs) as child:
        def forward(signum, _frame):
            child.send_signal(signum)

        handlers = {s: signal.signal(s, forward) for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
        try:
            code = child.wait()
            return code if code >= 0 else 128 - code
        finally:
            for sig, handler in handlers.items():
                signal.signal(sig, handler)


def build(stages, args, lease, key):
    local = Path.home() / ".local/bin/agent-build"
    scheduler = str(local) if local.is_file() else shutil.which("agent-build")
    prefix = [scheduler] if scheduler else [sys.executable, MOBILE.parent / "vendor/agent-build/agent-build"]
    # Each build stage gets its normal host limit. Keep one position in the
    # mobile queue across stages, and never retry a failed or timed-out stage.
    for stage in stages:
        code = managed(lease, [
            *prefix, "--cpu-cores", "3", "--mem", "1.5", "--max-wait", "45", "--",
            sys.executable, __file__, "--worker", stage, key, *args,
        ])
        if code:
            return code
    return 0


def main(args):
    if args == ["--status"]:
        status()
        return 0
    if args[0] == "--worker":
        # Recheck *after* the host wait too. A moving main must not turn
        # yesterday's queued RC into a green check on different sources.
        _, stage, key, *request = args
        if key and not unchanged(key, request):
            return 75
        os.environ["BUDDIES_MOBILE_WORKER"] = stage
        os.execvp("bash", ["bash", str(MOBILE / "scripts/build-ios.sh"), *request])
    stages, args = args[0].split(), args[1:]
    checks = args == ["--rc"] or stages == ["test"]
    label = "RC" if args == ["--rc"] else " ".join(stages)
    if "--filter" in args:
        label += " " + repr(args[args.index("--filter") + 1])[:90]
    return queued(label, partial(build, stages, args), args=args if checks else None)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
