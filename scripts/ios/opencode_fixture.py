"""OpenCode fixture reached only through the production listener proof over SSH."""
import asyncio
import base64
import json
import os
from pathlib import Path
import secrets
import time
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[2]
SCHEMA = json.loads((ROOT / "app/src/test/resources/opencode-2.2.6-contract.json").read_text())
SESSION = "ses_fixture"
SESSION_PATH = "/api/session/" + SESSION
TURN = "turn_fixture"
MESSAGE = "msg_fixture"
REVIEW = {
    "id": "per_fixture", "action": "Read file", "resources": ["plan.swift"],
    "turnID": TURN, "sessionID": SESSION,
}
PATCH = {
    "file": "plan.swift", "status": "modified", "additions": 1, "deletions": 1,
    "patch": "@@ -1 +1 @@\n-let status = 0\n+let status = 1",
}


def now():
    return time.time_ns() // 1_000_000


class OpenCode:
    def __init__(self, directory):
        self.location = {"directory": directory, "project": {"id": "proj_fixture", "canonical": directory}}
        self.password = secrets.token_hex(24)
        self.authorization = "Basic " + base64.b64encode(("opencode:" + self.password).encode()).decode()
        self.reads = self.violations = self.prompts = self.decisions = 0
        self.sent = self.saw_diff = self.reconciled = False
        self.created = now()
        self.prompt = None
        self.finished = None
        self.listeners = set()
        self.sequence = 0

    async def serve(self, reader, writer):
        activated = False
        try:
            while header := await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 30):
                line, *fields = header.decode("ascii").strip().split("\r\n")
                method, target, _ = line.split()
                headers = {key.lower(): value.strip() for key, value in (f.split(":", 1) for f in fields)}
                url = urlsplit(target)
                size = int(headers.get("content-length", 0))
                if not 0 <= size <= 131072 or "transfer-encoding" in headers:
                    return
                body = await reader.readexactly(size)
                auth = headers.get("authorization")
                if not activated and auth is not None:
                    self.violations += 1
                    return
                if method == "GET" and url.path == "/api/info":
                    activated = True
                    status, response = 200, {"pid": os.getpid(), "version": "2.2.6"}
                elif not activated or not secrets.compare_digest(auth or "", self.authorization):
                    status, response = 401, {}
                elif method == "GET" and url.path == "/api/event":
                    await self.stream(reader, writer)
                    return
                elif method == "GET":
                    status, response = self.read(url.path, parse_qs(url.query))
                elif method == "POST":
                    status, response = self.write(url.path, json.loads(body or b"{}"))
                else:
                    status, response = 405, {}
                data = json.dumps(response).encode()
                writer.write((f"HTTP/1.1 {status} Response\r\nContent-Type: application/json\r\n"
                              f"Content-Length: {len(data)}\r\n\r\n").encode() + data)
                await writer.drain()
                if headers.get("connection", "").lower() == "close":
                    break
        except (asyncio.IncompleteReadError, ConnectionError, TimeoutError, ValueError):
            pass
        finally:
            writer.close()

    async def stream(self, reader, writer):
        # Split a frame across HTTP chunks and across writes to exercise both decoders.
        writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                     b"Transfer-Encoding: chunked\r\nCache-Control: no-cache\r\n\r\n")
        queue = asyncio.Queue()
        self.listeners.add(queue)
        queue.put_nowait(b": connected\n\n")
        try:
            while not reader.at_eof():
                try:
                    frame = await asyncio.wait_for(queue.get(), 1)
                except TimeoutError:
                    frame = b": keepalive\n\n"
                for data in (frame[:3], frame[3:]):
                    writer.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                    await writer.drain()
                    await asyncio.sleep(0.005)
                self.sent |= b"session.text.delta" in frame
        finally:
            self.listeners.remove(queue)

    def emit(self, kind, **extra):
        self.sequence += 1
        frame = {"id": f"evt_{self.sequence}", "created": now(), "type": kind, "location": self.location,
                 "data": {"sessionID": SESSION, "turnID": TURN, **extra}}
        if kind.startswith(("session.text.", "session.step.")):
            frame["data"]["assistantMessageID"] = MESSAGE
        for queue in self.listeners:
            queue.put_nowait(b"data: " + json.dumps(frame).encode() + b"\n\n")

    def read(self, path, query):
        timestamp = {"created": self.created, "updated": self.finished or self.created}
        session = {"id": SESSION, "title": "Fixture review", "location": self.location, "time": timestamp}
        if self.finished:
            timestamp["idle"] = self.finished
            session["outcome"] = "succeeded"
            session["turnID"] = TURN
        pending = self.prompt is not None and not self.finished
        if path == "/openapi.json":
            return 200, SCHEMA
        if path == "/api/project":
            return 200, [self.location["project"]]
        if path == "/api/location":
            return 200, {"data": self.location}
        if path == "/api/session":
            return 200, {"data": [session] if query.get("parentID") == ["null"] else []}
        if path == "/api/session/active":
            self.reads += 1
            return 200, {"data": {SESSION: {"type": "running", "turnID": TURN}} if pending else {}}
        if path == SESSION_PATH:
            return 200, {"data": session}
        if path == SESSION_PATH + "/message":
            if not self.prompt:
                return 200, {"data": []}
            self.reconciled |= bool(self.finished)
            user = {**self.prompt, "text": self.prompt["payload"]["text"]}
            message = "Fixture complete" if self.finished else "Preview ready"
            assistant = {"id": MESSAGE, "type": "assistant", "time": self.prompt["time"],
                         "content": [{"type": "text", "text": message}]}
            return 200, {"data": [assistant, user]}
        if path in ("/api/permission/request", SESSION_PATH + "/permission"):
            return 200, {"data": [REVIEW] if pending else []}
        if path == SESSION_PATH + "/diff":
            self.saw_diff |= bool(pending)
            return 200, {"data": [PATCH] if self.prompt else []}
        if path in (SESSION_PATH + "/inbox", "/api/form", "/api/agent", "/api/model",
                    "/api/provider", "/api/command", "/api/fs/list"):
            return 200, {"data": []}
        return 404, {}

    def write(self, path, payload):
        if path == SESSION_PATH + "/prompt":
            self.prompts += 1
            if (self.prompt or payload.get("text") != "Review fixture"
                    or payload.get("delivery") not in ("queue", "steer")
                    or not payload.get("id", "").startswith("msg_")):
                return 400, {}
            self.prompt = {"id": payload["id"], "sessionID": SESSION, "type": "user",
                           "delivery": payload["delivery"], "time": {"created": now()},
                           "payload": {"text": payload["text"]}}
            self.emit("session.execution.started")
            self.emit("session.step.started")
            self.emit("session.text.started")
            self.emit("session.text.delta", delta="Preview ")
            self.emit("session.text.delta", delta="ready")
            self.emit("session.text.ended", text="Preview ready")
            self.emit("permission.asked", **REVIEW)
            return 200, {"data": self.prompt}
        if path == SESSION_PATH + "/permission/per_fixture/reply":
            self.decisions += 1
            if self.finished or not self.prompt or payload != {"decision": "once"}:
                return 409, {}
            self.finished = now()
            self.emit("permission.replied", requestID=REVIEW["id"])
            self.emit("session.execution.succeeded")
            return 200, {"data": True}
        return 404, {}

    def verify(self, ui):
        if self.violations or self.reads < 1:
            raise RuntimeError("Expected a protected read after activation on the same connection")
        if not (self.prompts == self.decisions == 1 and self.sent and self.saw_diff and self.reconciled):
            raise RuntimeError(f"SSH journey incomplete: prompts={self.prompts}, decisions={self.decisions}, "
                               f"stream={self.sent}, diff={self.saw_diff}, settled={self.reconciled}")
        print(("UI" if ui else "Unit") + " SSH fixture verified, all leases closed")
