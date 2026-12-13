import importlib.util
import os
from pathlib import Path
import runpy
import tempfile
import threading
import time
import unittest
from unittest import mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


ROOT = Path(__file__).resolve().parents[1] / "plugins" / "tiit-learning"
RUN = runpy.run_path(str(ROOT / "max_chat.py"))["run"]
CHAT = RUN.__globals__

PAGE = """<!doctype html><meta charset="utf-8">
<button>Чаты</button><button>Контакты</button><button>Звонки</button><button>Настройки</button>
<aside>
 <div class="search"><input class="field" type="search"></div>
 <div class="searchResultsList"></div>
</aside>
<script>
const list=document.querySelector('.searchResultsList');
function row(name, local) {
    let b=document.createElement('button');
    b.className='item';
    for (const attr of ['aria-haspopup','aria-controls','aria-expanded']) b.setAttribute(attr,'false');
    b.innerHTML='<div class="cell"><h3 class="title"><span class="name"></span></h3></div>';
    b.querySelector('.name').textContent=name;
    b.onclick=()=>{if (local) openFixture(name); else fetch('/wrong-chat')};
    list.append(b);
}
document.querySelector('input').oninput=e=>{
    row('Fixture Extra',false);
    row('Fixture',true);
    row('Wrong',true);
    row('Repeat',true);
    row('Mixed',true);
    row('Duplicate',false);
    row('Duplicate',false);
    const split=document.createElement('span'); split.className='separator'; list.append(split);
    row('Fixture',false);
    row('Global',false);
};
function openFixture(name) {
    const panel = document.querySelector('main');
    panel.hidden=false;
    panel.querySelector('.topbar .title').textContent=name==='Wrong'?'Other':name;
    if (name==='Repeat') {
        const button=panel.querySelector('button.container');
        button.after(button.cloneNode(true));
    }
    if (name==='Mixed') {
        const history=panel.querySelector('.history');
        history.after(history.cloneNode(true));
    }
}
function downloadFixture(){
    const a = document.createElement('a');
    a.href='/attachment';
    a.download='sample.txt';
    a.click();
}
</script>
<main hidden><div class="openedChat">
    <div class="topbar"><div class="headerWrapper"><button class="main"><span class="title"></span></button></div></div>
    <div class="history"><div class="history">
      <div class="messageWrapper"><div class="bubbleContent">
        <span class="name text">Hidden sender</span>
        <span class="text">Fixture message</span>
        <div class="attaches">
          <button class="container" onclick="downloadFixture()">
            <div class="fileIcon">icon</div><div class="title">sample.txt</div>
            <div class="info info--interactive">File</div>
          </button>
        </div>
      </div><div class="meta"><span class="text">8:10</span></div></div>
      <div class="messageWrapper"><div class="bubbleContent">
        <span class="text">Unrelated content</span>
        <div class="attaches">
          <button class="container"><div class="fileIcon">icon</div><div class="title">table.xls</div></button>
        </div>
      </div><div class="meta"><span class="text">Not a time</span></div></div>
    </div></div>
</div></main>"""


class MaxChatTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / "Hermes-TIIT"
        (self.root / "MaxBrowser").mkdir(parents=True)

    def test_invalid_requests_cannot_launch_chrome(self):
        with mock.patch.dict(CHAT, _load=mock.Mock()) as env:
            for args in (("send", "Demo"), ("read", ""), ("files", "Demo\n"), ("read", "Demo", "other"),
                         ("search", "Demo"), ("download", "Demo", "\x00"), ("read", "x" * 161)):
                self.assertEqual(RUN(self.root, *args), {"status": "blocked", "items": [], "partial": True})
            env["_load"].assert_not_called()

    def test_untrusted_strings_are_arguments_only_and_results_are_bounded(self):
        chat = """Example'); alert(42); ('"""
        query = '");window.location.replace("x")//'
        steps = []

        def call(method, **kwargs):
            if method == "Page.createIsolatedWorld":
                return {"executionContextId": 123}
            if method == "Input.insertText":
                self.assertEqual(kwargs["text"], chat)
                return {}
            self.assertEqual(method, "Runtime.callFunctionOn")
            self.assertEqual(kwargs["executionContextId"], 123)
            for value in (query, chat):
                self.assertNotIn(value, kwargs["functionDeclaration"])
            args = [arg["value"] for arg in kwargs["arguments"]]
            self.assertEqual(args[2:], ["search", chat, query])
            steps.append(args[1])
            values = {"open": "opened", "collect": ["demo\n" + "x" * 400] * 15}
            return {"result": {"value": values.get(args[1], "focused")}}

        with mock.patch.object(CHAT["time"], "sleep"):
            result = CHAT["_execute"](call, "frame", time.monotonic() + 10, "search", chat, query)
        self.assertEqual(result["status"], "ok")
        self.assertTrue(result["partial"])
        self.assertEqual(len(result["items"]), 10)
        self.assertTrue(all(len(item) <= 320 and "\n" not in item for item in result["items"]))

    def test_download_refuses_substitution_duplicate_or_large_transfer(self):
        for failure in ("substitution", "duplicate", "size", "wrong-frame", "canceled", None):
            with self.subTest(failure=failure):
                def save(name, trigger, deadline):
                    trigger(self.base)
                    return name

                call = mock.Mock()
                guid = "a" * 36

                def operate(step):
                    self.assertEqual(step, "download")
                    event = {"guid": guid, "frameId": "other" if failure == "wrong-frame" else "main",
                             "suggestedFilename": "x.txt" if failure == "substitution" else "sample.txt"}
                    call.on_download("Browser.downloadWillBegin", event)
                    if failure == "duplicate":
                        call.on_download("Browser.downloadWillBegin", event)
                    call.on_download("Browser.downloadProgress", {
                        "guid": guid, "totalBytes": 30_000_000 if failure == "size" else 100,
                        "state": "canceled" if failure == "canceled" else "completed"})
                    return "clicked"

                with mock.patch.dict(CHAT, _load=lambda name: {"save": save}):
                    args = (call, "main", operate, "sample.txt", time.monotonic() + 10)
                    if failure:
                        with self.assertRaises(ValueError):
                            CHAT["_download"](*args)
                        self.assertIn(mock.call("Browser.cancelDownload", guid=guid), call.call_args_list)
                    else:
                        self.assertEqual(CHAT["_download"](*args)["items"], ["sample.txt"])
                    self.assertEqual(call.call_args, mock.call("Browser.setDownloadBehavior", behavior="deny"))

    @unittest.skipUnless(os.name == "nt" and importlib.util.find_spec("psutil") and
                         importlib.util.find_spec("websockets"), "Requires managed Windows browser runtime")
    def test_isolated_browser(self):
        web = CHAT["_load"]("web_session.py")
        if not web["_executable"]():
            self.skipTest("No installed browser")
        web["_with_max"].__globals__["_lock"] = lambda host: web["_lock"](
            "fixture-" + self.base.name + ".invalid")
        files = CHAT["_load"]("max_files.py")
        files["save"].__globals__["_downloads"] = lambda: self.base
        modules = {"web_session.py": web, "max_files.py": files}
        visits = []

        class Local(BaseHTTPRequestHandler):
            def do_GET(self):
                visits.append(self.path)
                self.send_response(200)
                if self.path == "/attachment":
                    self.send_header("Content-Type", "text/plain")
                    self.send_header("Content-Disposition", 'attachment; filename="sample.txt"')
                    self.end_headers()
                    self.wfile.write(b"local fixture")
                    return
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(PAGE.encode())

            def log_message(self, *args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Local)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        origin = "http://127.0.0.1:" + str(server.server_port)
        with mock.patch.dict(os.environ, LOCALAPPDATA=str(self.base)), \
                mock.patch.dict(web["SITES"], {web["MAX"]: origin}), \
                mock.patch.dict(CHAT, _load=modules.__getitem__, ORIGIN=origin, SEARCH_PAUSE=0.05):
            self.assertEqual(RUN(self.root, "files", "Duplicate")["status"], "ambiguous")
            self.assertEqual(RUN(self.root, "files", "Global")["status"], "not_found")
            self.assertEqual(RUN(self.root, "read", "Wrong")["status"], "blocked")
            self.assertEqual(RUN(self.root, "read", "Mixed")["status"], "ambiguous")
            self.assertEqual(RUN(self.root, "download", "Repeat", "sample.txt")["status"], "ambiguous")
            for action, query, items in [
                    ("files", "", ["8:10 · sample.txt", "table.xls"]),
                    ("read", "", ["8:10 · Fixture message", "Unrelated content"]),
                    ("search", "fixture", ["8:10 · Fixture message"])]:
                with self.subTest(action=action):
                    self.assertEqual(RUN(self.root, action, "Fixture", query),
                                     {"status": "ok", "items": items, "partial": True})
            self.assertNotIn("/attachment", visits)
            saved = RUN(self.root, "download", "Fixture", "sample.txt")
            self.assertEqual(saved, {"status": "ok", "items": ["sample.txt"], "partial": True})
            self.assertEqual(visits.count("/attachment"), 1)
            self.assertEqual((self.base / "Hermes TIIT/MAX/sample.txt").read_bytes(), b"local fixture")
            self.assertNotIn("/wrong-chat", visits)
            self.assertFalse((self.root / "MaxBrowser" / "DevToolsActivePort").exists())
