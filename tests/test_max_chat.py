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
    row('Archive',true);
    row('Changed',true);
    row('Moved',true);
    row('Period',true);
    row('PeriodChanged',true);
    row('PeriodMoved',true);
    row('PeriodLimit',true);
    row('UnclearDate',true);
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
    if (['Archive','Changed','Moved'].includes(name)) installHistory(panel, name);
    if (name.startsWith('Period') || name==='UnclearDate') installPeriod(panel, name);
}
function installHistory(panel, name) {
    const scroller=panel.querySelector('.history');
    const history=scroller.firstElementChild;
    scroller.style.cssText='height:96px; overflow:auto; overflow-anchor:none';
    history.style.overflowY='auto';
    const first=history.firstElementChild;
    first.setAttribute('data-message-id','latest');
    first.style.height='65px';
    history.lastElementChild.style.height='31px';
    const spacer=document.createElement('div');
    spacer.style.height='120px';
    history.prepend(spacer);
    // More than 100 later DOM rows remain mounted when older rows arrive.
    for (let i=0; i<120; i++) {
        const row=document.createElement('div');
        row.className='messageWrapper';
        row.style.height='1px';
        first.before(row);
    }
    scroller.scrollTop=scroller.scrollHeight;
    let previous=scroller.scrollTop;
    let loaded=false;
    scroller.onscroll=()=>{
        if (scroller.scrollTop >= previous) return;
        previous=scroller.scrollTop;
        fetch('/scroll');
        if (loaded) return;
        loaded=true;
        setTimeout(()=>{
            if (name==='Changed') panel.querySelector('.topbar .title').textContent='Other';
            if (name==='Moved') window.history.pushState({}, '', '/other-chat');
            function older(id, clock, body) {
                const row=document.createElement('div');
                row.className='messageWrapper';
                row.style.height='24px';
                if (id) row.setAttribute('data-message-id',id);
                row.innerHTML=`<div class="bubbleContent"><span class="text">${body}</span></div>` +
                    `<div class="meta"><span class="text">${clock}</span></div>`;
                return row;
            }
            spacer.replaceWith(older('earliest','8:01','Fixture older message'),
                older('earliest','8:01','Fixture older message'),
                older('same-a','8:03','Fixture identical'), older('same-b','8:03','Fixture identical'),
                older(null,'8:06','Fixture without an ID'));
            const file=history.querySelector('.messageWrapper[data-message-id="earliest"] .bubbleContent');
            file.append(periodFile('earlier.xlsx'));
            first.replaceWith(first.cloneNode(true));
        },1100);
    };
}
function periodFile(name) {
    const attaches=document.createElement('div');
    attaches.className='attaches';
    attaches.innerHTML='<button class="container"><div class="fileIcon"></div><div class="title"></div></button>';
    attaches.querySelector('.title').textContent=name;
    attaches.querySelector('button').onclick=downloadFixture;
    return attaches;
}
function periodRow(clock, body='', name='') {
    const row=document.createElement('div');
    row.className='messageWrapper';
    row.style.height='23px';
    row.innerHTML='<div class="bubbleContent"><span class="text"></span></div>' +
        '<div class="meta"><span class="text"></span></div>';
    row.querySelector('.bubbleContent > .text').textContent=body;
    row.querySelector('.meta .text').textContent=clock;
    if (name) row.querySelector('.bubbleContent').append(periodFile(name));
    return row;
}
function capsule(day) {
    const result=document.createElement('div');
    result.className='capsuleSeparator';
    result.textContent=day;
    return result;
}
function installPeriod(panel, name) {
    const history=panel.querySelector('.history .history');
    const scroller=document.createElement('div');
    scroller.className='scrollListScrollable';
    scroller.style.cssText='height:96px; overflow:auto; overflow-anchor:none';
    history.replaceChildren(scroller);
    const updateIndices=()=>[...scroller.children].forEach((node, i)=>node.setAttribute('data-index', i));
    scroller.append(capsule('13 декабря 2026'), periodRow('8:10','', 'СЧЁТ_верх.xlsx'),
        periodRow('08:12','', 'Расчёт.xlsx'), periodRow('08:13','Сделали перерасчёт'));
    if (name==='UnclearDate') {
        scroller.append(capsule('дата отсутствует'), periodRow('21:00','', 'invoice-unknown.pdf'));
        scroller.prepend(capsule('30 ноября'), periodRow('23:30','', 'invoice-Nov.pdf'));
    }
    for (let i=0; i<125; i++) {
        const nameOfFile=name==='PeriodLimit' ? 'Invoice-' + i + '.pdf' : '';
        scroller.append(periodRow('12:00', '', nameOfFile));
    }
    if (name!=='UnclearDate') scroller.append(capsule('14 декабря 2026'), periodRow('7:00','', 'invoice-outside.pdf'));
    updateIndices();
    scroller.scrollTop=scroller.scrollHeight;
    let previous=scroller.scrollTop;
    let page=0;
    scroller.onscroll=()=>{
        if (scroller.scrollTop >= previous || page>2) return;
        previous=scroller.scrollTop;
        const next=++page;
        fetch('/period-scroll');
        setTimeout(()=>{
            if (name==='PeriodChanged') panel.querySelector('.topbar .title').textContent='Other';
            if (name==='PeriodMoved') window.history.pushState({}, '', '/other-chat');
            if (next===1) {
                scroller.prepend(capsule('8 декабря'), periodRow('09:00','Выставили счета'),
                    periodRow('09:30','', 'Invoice.2026.pdf'), periodRow('09:30','', 'Invoice.2026.pdf'),
                    periodRow('09:31','', 'Invoice.2026-rev2.pdf'));
            } else if (next===2) {
                scroller.prepend(capsule('1 декабря'), periodRow('07:05','', 'schet_demo.xml'));
            } else {
                scroller.prepend(capsule('30 ноября'), periodRow('23:40','', 'invoice-pre-period.pdf'));
            }
            updateIndices();
        }, 1100);
    };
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
                         ("search", "Demo"), ("history", "Demo"), ("history", "Demo", " "),
                         ("history", "Demo", "x" * 161), ("download", "Demo", "\x00"), ("read", "x" * 161),
                         ("period", "Demo", "invoice"), ("period", "Demo", "invoice", "2026-12-02", "2026-12-01"),
                         ("period", "Demo", "invoice", "2026-12-1", "2026-12-31"),
                         ("period", "Demo", "invoice", "2026-11-31", "2026-12-31"),
                         ("period", "Demo", "invoice", "2026-12-01", None),
                         ("search", "Demo", "invoice", "2026-12-01", "2026-12-01")):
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

    def test_history_obeys_scroll_and_time_limits(self):
        for remaining, expected in ((30, 4), (2, 0)):
            with self.subTest(remaining=remaining):
                steps = []

                def call(method, **kwargs):
                    if method == "Page.createIsolatedWorld":
                        return {"executionContextId": 123}
                    if method == "Input.insertText":
                        return {}
                    step = kwargs["arguments"][1]["value"]
                    steps.append(step)
                    values = {"focus": "focused", "open": "opened", "collect": ["Fixture"], "older": "scrolled"}
                    return {"result": {"value": values[step]}}

                with mock.patch.object(CHAT["time"], "sleep"):
                    deadline = time.monotonic() + remaining
                    if not expected:
                        # The initial collection succeeds just as the scroll budget expires.
                        def clock():
                            return deadline - 1 if "collect" in steps else deadline - 3

                        with mock.patch.object(CHAT["time"], "monotonic", clock):
                            result = CHAT["_execute"](call, "frame", deadline, "history", "Archive", "fixture")
                    else:
                        result = CHAT["_execute"](call, "frame", deadline, "history", "Archive", "fixture")
                self.assertEqual(steps.count("older"), expected)
                self.assertEqual(result, {"status": "ok", "items": ["Fixture"], "partial": True})

    def test_period_keeps_last_verified_page_when_prepend_exceeds_deadline(self):
        dates = ("2026-12-01", "2026-12-13")
        items = ["13.12.2026 08:10 · Файл · invoice.txt"]
        for verify, expected in (("verified", items), ("blocked", [])):
            with self.subTest(verify=verify):
                now = 0
                steps = []

                def sleep(seconds):
                    nonlocal now
                    now += seconds

                def call(method, **kwargs):
                    if method == "Page.createIsolatedWorld":
                        return {"executionContextId": 123}
                    if method == "Input.insertText":
                        return {}
                    args = [arg["value"] for arg in kwargs["arguments"]]
                    self.assertEqual(args[2:], ["period", "Period", "invoice", *dates, 100])
                    step = args[1]
                    steps.append(step)
                    if step == "collect":
                        value = "wait" if "older" in steps else {"items": items, "done": False, "partial": True}
                    else:
                        value = {"focus": "focused", "open": "opened", "older": "scrolled", "verify": verify}[step]
                    return {"result": {"value": value}}

                with mock.patch.object(CHAT["time"], "sleep", sleep), \
                        mock.patch.object(CHAT["time"], "monotonic", lambda: now):
                    result = CHAT["_execute"](call, "frame", 10, "period", "Period", "invoice", *dates)
                self.assertEqual(steps[-1], "verify")
                self.assertEqual(result, {"status": "ok" if expected else "blocked", "items": expected, "partial": True})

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
                    ("search", "fixture", ["8:10 · Fixture message"]),
                    ("search", "SAMPLE", ["8:10 · sample.txt"])]:
                with self.subTest(action=action):
                    self.assertEqual(RUN(self.root, action, "Fixture", query),
                                     {"status": "ok", "items": items, "partial": True})
            self.assertEqual(RUN(self.root, "search", "Archive", "older"),
                             {"status": "ok", "items": [], "partial": True})
            self.assertNotIn("/scroll", visits)
            self.assertEqual(RUN(self.root, "history", "Archive", "FIXTURE"), {
                "status": "ok", "partial": True, "items": [
                    "8:01 · Fixture older message", "8:03 · Fixture identical", "8:03 · Fixture identical",
                    "8:06 · Fixture without an ID", "8:10 · Fixture message"]})
            self.assertEqual(visits.count("/scroll"), 3)
            self.assertEqual(RUN(self.root, "history", "Archive", "EARLIER"),
                             {"status": "ok", "items": ["8:01 · earlier.xlsx"], "partial": True})
            for name in ("Changed", "Moved"):
                with self.subTest(name=name):
                    self.assertEqual(RUN(self.root, "history", name, "fixture"),
                                     {"status": "blocked", "items": [], "partial": True})
            dates = ("2026-12-01", "2026-12-13")
            self.assertEqual(RUN(self.root, "period", "Period", "счёта", *dates), {
                "status": "ok", "partial": False, "items": [
                    "01.12.2026 07:05 · Файл · schet_demo.xml",
                    "08.12.2026 09:00 · Текст · Выставили счета",
                    "08.12.2026 09:30 · Файл · Invoice.2026.pdf",
                    "08.12.2026 09:30 · Файл · Invoice.2026.pdf",
                    "08.12.2026 09:31 · Файл · Invoice.2026-rev2.pdf",
                    "13.12.2026 08:10 · Файл · СЧЁТ_верх.xlsx"]})
            self.assertEqual(visits.count("/period-scroll"), 3)
            for name in ("PeriodChanged", "PeriodMoved"):
                with self.subTest(name=name):
                    self.assertEqual(RUN(self.root, "period", name, "invoice", *dates),
                                     {"status": "blocked", "items": [], "partial": True})
            limited = RUN(self.root, "period", "PeriodLimit", "invoice", *dates)
            self.assertEqual((limited["status"], limited["partial"], len(limited["items"])), ("ok", True, 100))
            self.assertEqual(RUN(self.root, "period", "UnclearDate", "invoice", *dates), {
                "status": "ok", "partial": True, "items": ["13.12.2026 08:10 · Файл · СЧЁТ_верх.xlsx"]})
            self.assertNotIn("/attachment", visits)
            saved = RUN(self.root, "download", "Fixture", "sample.txt")
            self.assertEqual(saved, {"status": "ok", "items": ["sample.txt"], "partial": True})
            self.assertEqual(visits.count("/attachment"), 1)
            self.assertEqual((self.base / "Hermes TIIT/MAX/sample.txt").read_bytes(), b"local fixture")
            self.assertNotIn("/wrong-chat", visits)
            self.assertFalse((self.root / "MaxBrowser" / "DevToolsActivePort").exists())
