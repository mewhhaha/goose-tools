"""A language client for the tests: one server process, and its questions."""
import json
import os
import select
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "bin/goose-tools"


class Client:
    def __init__(self, folder, encoding="utf-8", configuration=True, options=None, args=()):
        self.process = subprocess.Popen([TOOL, "lsp", *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.buffer = b""
        self.last = 0
        self.versions = {}
        self.texts = {}
        self.diagnostics = {}       # By file name, the last sent.
        self.published = 0
        self.refreshed = []         # What it asked to be asked again.
        self.configured = 0         # Questions of the server's answered.
        self.configuration = configuration
        self.folder = Path(folder)
        self.info = self.ask("initialize", {
            "processId": None, "rootUri": self.uri(folder),
            "workspaceFolders": [{"uri": self.uri(folder), "name": "test"}],
            "initializationOptions": options or {},
            "capabilities": {"general": {"positionEncodings": [encoding]},
                             "workspace": {"configuration": configuration, "semanticTokens": {"refreshSupport": True},
                                           "inlayHint": {"refreshSupport": True}}},
        })
        self.tell("initialized", {})

    @staticmethod
    def uri(path):
        return Path(path).as_uri()

    def send(self, message):
        body = json.dumps({"jsonrpc": "2.0", **message}).encode()
        self.process.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        self.process.stdin.flush()

    def read(self, timeout=20):
        """The next message, or None if none comes in time."""
        while True:
            head, separator, rest = self.buffer.partition(b"\r\n\r\n")
            if separator:
                length = int(head.split(b":")[1])
                if len(rest) >= length:
                    self.buffer = rest[length:]
                    return json.loads(rest[:length])
            if not select.select([self.process.stdout], [], [], timeout)[0]:
                return None
            data = os.read(self.process.stdout.fileno(), 65536)
            if not data:
                raise EOFError(f"the server ended with {self.process.wait()}")
            self.buffer += data

    def take(self, message):
        """Deals with a message that is not an answer."""
        if message.get("method") == "textDocument/publishDiagnostics":
            params = message["params"]
            self.diagnostics[params["uri"].rsplit("/", 1)[1]] = params["diagnostics"]
            self.published += 1
        elif message.get("method") == "workspace/configuration":
            self.configured += 1
            self.send({"id": message["id"], "result": [None]})
        elif message.get("method", "").endswith("/refresh"):
            self.refreshed.append(message["method"])
            self.send({"id": message["id"], "result": None})
        else:
            raise AssertionError(f"unexpected message {message}")

    def ask(self, method, params, error=False):
        self.last += 1
        self.send({"id": self.last, "method": method, "params": params})
        while True:
            message = self.read()
            if message is None:
                raise TimeoutError(method)
            if message.get("id") == self.last and "method" not in message:
                if error:
                    return message["error"]
                if "error" in message:
                    raise RuntimeError(message["error"]["message"])
                return message["result"]
            self.take(message)

    def tell(self, method, params):
        self.send({"method": method, "params": params})

    def settle(self):
        """Waits until the server has nothing more to say."""
        while True:
            before = self.configured
            self.ask("workspace/symbol", {"query": "\0"})
            if self.configured == before:
                break

    def open(self, path, text=None):
        path = Path(path)
        text = path.read_text() if text is None else text
        self.versions[path], self.texts[path] = 1, text
        self.tell("textDocument/didOpen", {"textDocument": {
            "uri": self.uri(path), "languageId": "goose", "version": 1, "text": text}})
        self.settle()

    def edit(self, path, text):
        path = Path(path)
        self.versions[path] += 1
        self.texts[path] = text
        self.tell("textDocument/didChange", {
            "textDocument": {"uri": self.uri(path), "version": self.versions[path]},
            "contentChanges": [{"text": text}]})

    def place(self, path, line, character):
        return {"textDocument": {"uri": self.uri(path)}, "position": {"line": line, "character": character}}

    def find(self, path, mark, nth=1, inside=0):
        """The position of the nth `mark` in a file, `inside` bytes in."""
        text = self.texts[Path(path)]
        at = -1
        for _ in range(nth):
            at = text.index(mark, at + 1)
        at += inside
        line = text.count("\n", 0, at)
        return self.place(path, line, len(text[text.rfind("\n", 0, at) + 1:at].encode()))

    def at(self, method, path, mark, nth=1, inside=0, **more):
        return self.ask("textDocument/" + method, {**self.find(path, mark, nth, inside), **more})

    def close(self):
        if self.process.poll() is None:
            self.ask("shutdown", None)
            self.tell("exit", None)
        self.process.stdin.close()
        self.process.stdout.close()
        return self.process.wait(10)
