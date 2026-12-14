from contextlib import nullcontext
import importlib.util
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import threading
import time
import unittest
import uuid
from unittest import mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from types import SimpleNamespace

SCRIPT = Path(__file__).resolve().parents[1] / "plugins" / "tiit-learning" / "web_session.py"
PROBE = runpy.run_path(str(SCRIPT))["probe"]
WEB = PROBE.__globals__
MAX = WEB["MAX"]


class FakeConnection:
    def __init__(self, state, failed=False):
        self.state = state
        self.sent = []
        self.failed = failed

    def send(self, data):
        self.sent.append(json.loads(data))

    def recv(self, timeout):
        call = self.sent[-1]
        result = {
            "Target.createTarget": {"targetId": "new"},
            "Target.attachToTarget": {"sessionId": "isolated"},
            "Page.navigate": {"errorText": "fixture"} if self.failed else {"frameId": "main"},
            "Page.createIsolatedWorld": {"executionContextId": 123},
            "Runtime.evaluate": {"result": {"value": self.state}},
        }[call["method"]]
        return json.dumps({"id": call["id"], "result": result})


class WebSessionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / "Hermes-TIIT"
        self.folder = self.root / "MaxBrowser"
        self.folder.mkdir(parents=True)
        env = mock.patch.dict(os.environ, LOCALAPPDATA=str(self.base))
        env.start()
        self.addCleanup(env.stop)

    def test_unsupported_hosts_never_launch(self):
        for value in (None, [], "localhost", "127.0.0.1", "https://web.max.ru", "web.max.ru.",
                      "web.max.ru:443", "Web.Max.Ru", "web.max.ru@other", "example.org", "../MaxBrowser"):
            self.assertEqual(PROBE(self.root, value), "unknown")
        self.assertEqual(WEB["_profile"](self.base, MAX), None)

    def test_older_process_cannot_supply_endpoint_or_replace_marker(self):
        path = "/devtools/browser/" + "a" * 36
        marker = self.folder / "DevToolsActivePort"
        marker.write_bytes(("31415\n" + path).encode())
        child = mock.Mock()
        child.poll.return_value = None
        proc = mock.Mock()
        for ip in (None, "0.0.0.0", "::"):
            proc.net_connections.return_value = ([] if not ip else [
                SimpleNamespace(status="LISTEN", laddr=SimpleNamespace(ip=ip, port=31415))])
            with self.assertRaises(TimeoutError):
                WEB["_endpoint"](child, proc, self.folder, time.monotonic() + 0.05)
        WEB["_remove_marker"](self.folder, ("30303", path))
        self.assertTrue(marker.exists())
        WEB["_remove_marker"](self.folder, ("31415", path))
        self.assertFalse(marker.exists())

    def test_browser_profile_in_use(self):
        process = mock.Mock(info={"name": "chrome.exe"})
        psutil = mock.Mock()
        psutil.process_iter.return_value = [process]
        process.cmdline.return_value = ["chrome.exe", "--user-data-dir=" + str(self.folder) + "-other"]
        self.assertFalse(WEB["_busy"](self.folder, psutil))
        process.cmdline.return_value = ["chrome.exe", "--user-data-dir=" + str(self.folder)]
        self.assertTrue(WEB["_busy"](self.folder, psutil))

    def test_slow_forced_exit_preserves_browser_result_and_reaps_process(self):
        endpoint = ("31415", "/devtools/browser/" + "a" * 36)
        marker = self.folder / "DevToolsActivePort"
        marker.write_text("\n".join(endpoint), encoding="ascii")
        child = mock.Mock(pid=123)
        child.poll.return_value = None

        def wait(timeout):
            if not child.kill.called or timeout <= 1:
                # The browser ignores Browser.close and outlasts the old
                # one-second limit after forced termination under load.
                raise subprocess.TimeoutExpired("synthetic-browser", timeout)
            return 1

        child.wait.side_effect = wait
        sock = mock.Mock()
        sock.getpeername.return_value = ("127.0.0.1", 31415)
        sock.getsockname.return_value = ("127.0.0.1", 45678)
        psutil = mock.Mock()
        psutil.Process.return_value.net_connections.return_value = [
            SimpleNamespace(laddr=sock.getpeername(), raddr=sock.getsockname())]
        connect = mock.Mock(return_value=nullcontext(mock.Mock()))
        with mock.patch.object(subprocess, "CREATE_NO_WINDOW", 0, create=True), \
                mock.patch.object(subprocess, "Popen", return_value=child), \
                mock.patch.object(WEB["socket"], "create_connection", return_value=nullcontext(sock)), \
                mock.patch.dict(WEB, _endpoint=mock.Mock(return_value=endpoint),
                                _inspect=mock.Mock(return_value="ambiguous"), _busy=mock.Mock(return_value=False)), \
                mock.patch.object(WEB["time"], "monotonic", return_value=100):
            self.assertEqual(WEB["_check"](self.base / "chrome.exe", self.folder, MAX, psutil, connect, 110),
                             "ambiguous")
        child.kill.assert_called_once_with()
        self.assertEqual(child.wait.call_args_list, [mock.call(timeout=2), mock.call(timeout=14)])
        self.assertFalse(marker.exists())

    def test_closed_navigation_set_and_no_session_data(self):
        for flags in (7, 11, 13, 14, 15, "login", "ambiguous"):
            sections = []
            ws = FakeConnection(flags)
            with mock.patch.object(WEB["time"], "sleep"):
                result = WEB["_inspect"](ws, MAX, time.monotonic() + 3, sections)
            if type(flags) is int:
                self.assertEqual(result, "active")
                self.assertEqual(sections, [label for i, label in enumerate(WEB["NAV"]) if flags & (1 << i)])
            else:
                self.assertEqual(result, flags)
                self.assertEqual(sections, [])
            self.assertEqual(ws.sent[0]["params"]["url"], "about:blank")
            self.assertEqual(ws.sent[1]["params"]["targetId"], "new")
            self.assertEqual(ws.sent[2]["params"]["url"], "https://web.max.ru/")
            self.assertTrue(all(c.get("sessionId") == "isolated" for c in ws.sent[2:]))
        self.assertEqual(WEB["_inspect"](FakeConnection("active", failed=True), MAX,
                                        time.monotonic() + 1), "unavailable")

    def test_unknown_data_never_forwarded(self):
        for data in (0, 3, 16, "active", ["example"], "unrecognized"):
            sections = []
            with mock.patch.object(WEB["time"], "sleep"), mock.patch.object(
                    WEB["time"], "monotonic", side_effect=range(50)):
                result = WEB["_inspect"](FakeConnection(data), MAX, 11, sections)
            self.assertEqual((result, sections), ("unknown", []))
        for host in WEB["SITES"]:
            detector = WEB["_detector"](host)
            self.assertIn("location.origin !== " + json.dumps("https://" + host), detector)
            self.assertNotRegex(detector, r"cookie|localStorage|sessionStorage|innerText|innerHTML|fetch\(|click\(")

    @unittest.skipUnless(os.name == "nt", "Windows profile locks")
    def test_windows_mutex_and_distinct_host_profiles(self):
        self.assertEqual(WEB["_profile"](self.root, MAX), self.folder)
        self.assertIsNone(WEB["_profile"](self.root, "web.telegram.org"))
        results = []
        host = uuid.uuid4().hex + ".invalid"

        def contender():
            with WEB["_lock"](host) as acquired:
                results.append(acquired)

        with WEB["_lock"](host) as acquired:
            self.assertTrue(acquired)
            thread = threading.Thread(target=contender)
            thread.start()
            thread.join(2)
        self.assertEqual(results, [False])

    @unittest.skipUnless(os.name == "nt" and importlib.util.find_spec("psutil") and
                         importlib.util.find_spec("websockets"), "Requires managed Windows browser runtime")
    def test_headless_local_only_twice_and_navigation_failure_closes_browser(self):
        import psutil
        from websockets.sync.client import connect
        exe = WEB["_executable"]()
        if not exe:
            self.skipTest("No installed browser")
        lock = WEB["_lock"]
        prefix = uuid.uuid4().hex + "."
        patch = mock.patch.dict(WEB, _lock=lambda host: lock(prefix + host))
        patch.start()
        self.addCleanup(patch.stop)

        class Local(BaseHTTPRequestHandler):
            content = "<button>Контакты</button><button>Звонки</button><button>Настройки</button>"

            def do_GET(self):
                if self.content is None:
                    self.close_connection = True
                    return
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(self.content.encode())

            def log_message(self, *args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Local)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        with mock.patch.dict(WEB["SITES"], {MAX: "http://127.0.0.1:" + str(server.server_port)}):
            sections = []
            self.assertEqual(PROBE(self.root, MAX, sections=sections), "active")
            self.assertEqual(sections, ["Контакты", "Звонки", "Настройки"])
            Local.content = "<button>Войти по номеру телефона</button>"
            self.assertEqual(PROBE(self.root, MAX), "login")
            self.assertFalse(WEB["_busy"](self.folder, psutil))
            self.assertFalse((self.folder / "DevToolsActivePort").exists())
            Local.content = None
            status = WEB["_check"](exe, self.folder, MAX, psutil, connect, time.monotonic() + 8)
            self.assertEqual(status, "unavailable")
            self.assertFalse(WEB["_busy"](self.folder, psutil))
            self.assertFalse((self.folder / "DevToolsActivePort").exists())
        examples = {
            "web.telegram.org": ('<div id="column-left"><div class="sidebar-header">Menu</div>'
                                 '<div class="chatlist">List</div></div>', "active"),
            "web.whatsapp.com": ("<button>Log in with phone number</button>", "login"),
            "mail.yandex.ru": ('<a href="#inbox">Inbox</a><a href="#compose">Compose</a>', "active"),
        }
        for host, (content, expected) in examples.items():
            with self.subTest(host=host), mock.patch.dict(
                    WEB["SITES"], {host: "http://127.0.0.1:" + str(server.server_port)}):
                Local.content = content
                folder = self.root / "WebProfiles" / host
                folder.mkdir(parents=True)
                self.assertEqual(PROBE(self.root, host), expected)
                self.assertFalse((folder / "DevToolsActivePort").exists())
