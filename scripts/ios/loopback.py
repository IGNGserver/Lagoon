"""Run a command against isolated, password-authenticated SSH simulator fixtures."""
import argparse
import asyncio
import base64
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import signal
import sys
import tempfile
from contextlib import AsyncExitStack, asynccontextmanager, suppress

import asyncssh

from opencode_fixture import OpenCode

ROOT = Path(__file__).resolve().parents[2]
HOST = "127.0.0.1"
USER = "lagoon"


def remote_helper(name):
    source = (ROOT / "ios/Lagoon/Transport/SSHRemote.swift").read_text()
    return re.search(r'static let ' + name + r' = #"""\n(.*?)\n"""#', source, re.DOTALL)[1]


PREFIX = remote_helper("searchPath") + "\n"
DISCOVER = remote_helper("discover")
PROOF = remote_helper("proof")


class Login(asyncssh.SSHServer):
    def __init__(self, fixture):
        self.fixture = fixture

    def connection_made(self, connection):
        self.fixture.connections.add(self)
        self.fixture.mark("SSH connection")

    def connection_lost(self, exc):
        self.fixture.connections.discard(self)

    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        if username != USER or not secrets.compare_digest(password.encode(), self.fixture.password.encode()):
            return False
        self.fixture.mark("login")
        if self.fixture.api.finished:
            self.fixture.mark("reconnected")
            self.fixture.reopened = True
            # Require another protected history read after the UI relaunch.
            self.fixture.api.reconciled = False
        return True


class TestFiles(asyncssh.SFTPServer):
    """Only the in-fixture test file and its directory exist over SFTP."""
    def __init__(self, channel, workspace):
        super().__init__(channel)
        self.workspace = workspace

    def map_path(self, path):
        if path not in (self.workspace, self.workspace + b"/hello.txt"):
            raise asyncssh.SFTPPermissionDenied("Outside test directory")
        return path

    def listdir(self, path):
        self.map_path(path)
        return [b"hello.txt"]

    def open(self, path, pflags, attrs):
        if pflags != asyncssh.FXF_READ:
            raise asyncssh.SFTPPermissionDenied("Read-only")
        return super().open(path, pflags, attrs)


class Fixture:
    def __init__(self, home, ui):
        self.home = home
        self.ui = ui
        self.reopened = False
        self.registration = home / ".local/state/opencode/service.json"
        self.workspace = self.registration.parent / "workspace"
        self.workspace.mkdir(parents=True)
        (self.workspace / "hello.txt").write_text("hello")
        self.password = secrets.token_hex(12)
        self.connections = set()
        self.api = OpenCode(str(self.workspace))
        self.steps = set()

    def mark(self, step):
        if step not in self.steps:
            self.steps.add(step)
            print("UI" if self.ui else "Unit", "fixture", step, flush=True)

    def allowed_helper(self, command):
        # No generic shell, real user's environment, arbitrary path or external target.
        args = shlex.split(command)
        if len(args) != 6 or args[:4] != ["exec", "python3", "-u", "-c"]:
            raise ValueError("Unexpected command")
        script, encoded = args[4:]
        params = json.loads(base64.b64decode(encoded, validate=True))
        if not isinstance(params, dict):
            raise ValueError("Unexpected parameters")
        if script == DISCOVER and params.get("path") in ("", str(self.registration)):
            self.mark("registration")
            return DISCOVER, encoded
        if script == PROOF and all(params.get(k) == v for k, v in {
            "kind": "opencode", "path": str(self.registration),
            "host": HOST, "pid": os.getpid(), "port": self.api.port,
        }.items()):
            self.mark("listener check")
            return PROOF, encoded
        raise ValueError("Unexpected helper or route")

    async def execute(self, process):
        command = (process.command or "").removeprefix(PREFIX)
        if command == "printf 'hello'":
            process.stdout.write(b"hello")
            process.exit(0)
            return
        try:
            script, encoded = self.allowed_helper(command)
        except (ValueError, TypeError):
            process.exit(127)
            return
        # Record only a line number for failed fixture checks. Never log helper
        # arguments, exception text, the registration file, or SSH streams.
        if script == PROOF:
            script = PROOF.replace(
                "except Denied:\n    if not announced:",
                "except Denied:\n    import traceback\n"
                "    print(traceback.extract_tb(sys.exc_info()[2])[0].lineno, file=sys.stderr)\n"
                "    if not announced:")
        child = await asyncio.create_subprocess_exec(
            sys.executable, "-I", "-u", "-c", script, encoded,
            cwd=self.home, env={"HOME": str(self.home), "PATH": os.defpath, "LC_ALL": "C"},
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )

        async def input_data():
            try:
                while block := await process.stdin.read(16384):
                    child.stdin.write(block)
                    await child.stdin.drain()
            finally:
                child.stdin.close()

        pump = asyncio.create_task(input_data())
        first = True
        try:
            while block := await child.stdout.read(16384):
                if first and script != DISCOVER:
                    for status in ("READY", "UNVERIFIED", "UNSUPPORTED", "UNAVAILABLE"):
                        if block.startswith(f"LAGOON_SOCKET_{status}_V1".encode()):
                            self.mark("socket " + status)
                first = False
                process.stdout.write(block)
                await process.stdout.drain()
            result = await child.wait()
            line = (await child.stderr.read(12)).strip()
            if line.isdigit():
                self.mark("listener declined at proof line " + line.decode())
            process.exit(result)
        finally:
            pump.cancel()
            await asyncio.gather(pump, return_exceptions=True)
            if child.returncode is None:
                with suppress(ProcessLookupError):
                    child.terminate()
                await child.wait()

    @asynccontextmanager
    async def serve(self, config):
        async with await asyncio.start_server(self.api.serve, HOST, 0, limit=32768) as http:
            self.api.port = http.sockets[0].getsockname()[1]
            self.registration.write_text(json.dumps({
                "url": f"http://{HOST}:{self.api.port}", "pid": os.getpid(),
                "version": "2.2.6", "id": "fixture", "password": self.api.password,
            }))
            key = asyncssh.generate_private_key("ssh-ed25519")
            async with await asyncssh.create_server(
                lambda: Login(self), HOST, 0, server_host_keys=[key], config=None,
                process_factory=self.execute, allow_pty=False, encoding=None,
                sftp_factory=lambda channel: TestFiles(channel, bytes(self.workspace)),
            ) as ssh:
                settings = {
                    "host": HOST, "port": ssh.get_port(), "username": USER, "password": self.password,
                    "algorithm": key.get_algorithm(), "fingerprint": key.get_fingerprint("sha256"),
                    "registrationPath": str(self.registration),
                }
                # Exclusive create. A pre-existing developer fixture must never be overwritten.
                with config.open("x") as output:
                    json.dump(settings, output)
                try:
                    yield self
                finally:
                    config.unlink()

    async def verify(self):
        for _ in range(50):
            if not self.connections:
                break
            await asyncio.sleep(0.1)
        if self.connections:
            raise RuntimeError("SSH lease still open after tests")
        if self.ui and not self.reopened:
            raise RuntimeError("The UI did not reconnect after completion")
        self.api.verify(self.ui)


async def run_tests(cmd, fixtures):
    # Never forward even a failed assertion containing the disposable secrets.
    sensitive = [value.encode() for f in fixtures for value in
                 (f.password, f.api.password, f.api.authorization.removeprefix("Basic "))]
    child = await asyncio.create_subprocess_exec(
        *cmd, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT, limit=8 << 20
    )
    loop = asyncio.get_running_loop()
    loop.add_signal_handler(signal.SIGTERM, asyncio.current_task().cancel)
    try:
        async with asyncio.timeout(1140):
            async for line in child.stdout:
                for secret in sensitive:
                    line = line.replace(secret, b"<redacted>")
                # Keep test assertions and milestones, suppress compiler invocations and input events.
                if "xcodebuild" in cmd and not any(marker in line for marker in (
                        b"error:", b"warning:", b"Test Case", b"Testing failed", b"TEST FAILED",
                        b"Failing tests", b"Executed ", b"Test Suite", b"Test case", b"Test session",
                        b"Restarting after", b"fatal error", b"TEST SUCCEEDED", b"Lagoon check")):
                    continue
                sys.stdout.buffer.write(line)
                sys.stdout.buffer.flush()
            return await child.wait()
    finally:
        loop.remove_signal_handler(signal.SIGTERM)
        if child.returncode is None:
            with suppress(ProcessLookupError):
                child.terminate()
            try:
                await asyncio.wait_for(child.communicate(), timeout=5)
            except TimeoutError:
                with suppress(ProcessLookupError):
                    child.kill()
                await child.communicate()


async def run(args):
    os.umask(0o077)
    scratch = os.environ.get("RUNNER_TEMP") or os.environ.get("BUILD_SCRATCH_ROOT") or Path.home() / ".build"
    async with AsyncExitStack() as stack:
        fixtures = []
        for ui, config in ((False, args.unit), (True, args.ui)):
            if config:
                home = stack.enter_context(tempfile.TemporaryDirectory(prefix="lagoon-ssh-", dir=scratch))
                fixture = Fixture(Path(home).resolve(), ui)
                await stack.enter_async_context(fixture.serve(config))
                fixtures.append(fixture)
        cmd = args.command[1:] if args.command[:1] == ["--"] else args.command
        commands = [cmd]
        if args.simulator:
            from simulator import test_commands
            commands = test_commands(cmd, *args.simulator)
        for command in commands:
            if args.simulator:
                print("Simulator step", command[-1] if command[0] == "xcodebuild" else "boot", flush=True)
            result = await run_tests(command, fixtures)
            if result:
                break
        if result:
            for fixture in fixtures:
                api = fixture.api
                print("UI" if fixture.ui else "Unit",
                      f"fixture reads={api.reads} violations={api.violations} prompts={api.prompts} "
                      f"decisions={api.decisions} streamed={api.sent} diff={api.saw_diff} "
                      f"history={api.reconciled} reopened={fixture.reopened}", flush=True)
        else:
            for fixture in fixtures:
                await fixture.verify()
        return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--unit", type=Path, required=True)
    parser.add_argument("--ui", type=Path)
    parser.add_argument("--simulator", nargs=2, metavar=("DEVICE", "RESULT"))
    parser.add_argument("command", nargs=argparse.REMAINDER)
    raise SystemExit(asyncio.run(run(parser.parse_args())))
