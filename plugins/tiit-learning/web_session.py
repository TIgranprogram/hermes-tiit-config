"""On-demand checks of dedicated browser profiles. No client for existing sessions."""
import contextlib
import ctypes
import json
import logging
import os
from pathlib import Path
import re
import socket
import subprocess
import time


MAX = "web.max.ru"
NAV = ("Чаты", "Контакты", "Звонки", "Настройки")
SITES = {host: "https://" + host for host in (
    MAX, "web.telegram.org", "web.whatsapp.com", "mail.yandex.ru",
)}

# Fixed selectors only. The page returns a small enum, never DOM, labels, account
# identifiers, QR contents or a URL. A partial match isn't proof of a session.
_DETECTORS = {
    MAX: """
        const menu = ['Чаты','Контакты','Звонки','Настройки'].map(button);
        const nav = menu.filter(Boolean).length;
        const login = ['Войти по номеру телефона','Войти по QR-коду','Войти по телефону',
                       'Войти по номеру','Войти по QR'].some(button);
        const status = classify(nav >= 3, login, nav > 0);
        return status === 'active' ? menu.reduce((m,b,i)=>m | (b << i), 0) : status;
    """,
    "web.telegram.org": """
        return classify(visible('#column-left .chatlist, #LeftColumn .chat-list') &&
                        visible('#column-left .sidebar-header, #LeftColumn .left-header'),
                        visible('#auth-pages .auth-phone-number-form, #auth-pages .auth-qr-form, .Auth .auth-form') &&
                        (visible('input[type=tel]') || button('Log in by phone Number') || button('Войти по номеру телефона')));
    """,
    "web.whatsapp.com": """
        return classify(visible('#pane-side') && visible('#side header, #side [role=toolbar]'),
                        button('Log in with phone number') || button('Войти по номеру телефона'));
    """,
    "mail.yandex.ru": """
        return classify(visible('a[href="#inbox"], a[href$="/#inbox"]') &&
                        visible('a[href="#compose"], a[href$="/#compose"]'),
                        button('Войти в почту') || button('Log in to Mail'));
    """,
}


def _detector(host):
    return """(() => {
        if (location.origin !== %s || window !== window.top || !isSecureContext) return 'unknown';
        const shown = el => !!el && el.getClientRects().length > 0 &&
                            getComputedStyle(el).visibility === 'visible';
        const visible = css => Array.from(document.querySelectorAll(css)).some(shown);
        const button = label => {
            const match = document.evaluate(
                "//button[@aria-label='"+label+"' or @title='"+label+"' or .//text()[normalize-space(.)='"+label+"']]" +
                "|//*[@role='button' and @aria-label='"+label+"']",
                document, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
            for (let i=0; i<match.snapshotLength; i++) if (shown(match.snapshotItem(i))) return true;
            return false;
        };
        const classify = (active, login, partial=active) =>
            login && partial ? 'ambiguous' : active ? 'active' : login ? 'login' : 'unknown';
        %s
    })()""" % (json.dumps(SITES[host]), _DETECTORS[host])


def _safe(path):
    return all(not p.is_symlink() and not (getattr(p.lstat(), "st_file_attributes", 0) & 0x400)
               for p in (path, *path.parents))


def _profile(root, host):
    base = Path(os.environ["LOCALAPPDATA"])
    if (not base.is_absolute() or not re.fullmatch("[A-Za-z]:", base.drive) or
            root != base / "Hermes-TIIT" or ".." in root.parts):
        return None
    folder = root / "MaxBrowser" if host == MAX else root / "WebProfiles" / host
    if not folder.is_dir() or not _safe(folder):
        return None
    for name in ("Default", "Local State", "DevToolsActivePort"):
        entry = folder / name
        if entry.is_symlink() or (entry.exists() and not _safe(entry)):
            return None
    return folder


def _executable():
    for relative in (r"Google\Chrome\Application\chrome.exe", r"Microsoft\Edge\Application\msedge.exe"):
        for key in ("ProgramW6432", "ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"):
            if os.environ.get(key):
                path = Path(os.environ[key]) / relative
                if path.is_absolute() and path.is_file() and _safe(path):
                    return path
    return None


@contextlib.contextmanager
def _lock(host):
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.CreateMutexW.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_wchar_p]
    kernel.CreateMutexW.restype = ctypes.c_void_p
    kernel.WaitForSingleObject.argtypes = [ctypes.c_void_p, ctypes.c_uint]
    kernel.ReleaseMutex.argtypes = kernel.CloseHandle.argtypes = [ctypes.c_void_p]
    handle = kernel.CreateMutexW(None, False, "Local\\HermesTIIT.Web." + host)
    if not handle:
        raise OSError
    try:
        acquired = kernel.WaitForSingleObject(handle, 0) in (0, 128)
        try:
            yield acquired
        finally:
            if acquired:
                kernel.ReleaseMutex(handle)
    finally:
        kernel.CloseHandle(handle)


def _busy(folder, psutil):
    for process in psutil.process_iter(["name"]):
        if (process.info["name"] or "").lower() not in ("chrome.exe", "msedge.exe"):
            continue
        try:
            args = process.cmdline()
        except psutil.NoSuchProcess:
            continue
        except psutil.AccessDenied:
            # Never risk forwarding an invocation to an inaccessible browser.
            return True
        for arg in args:
            key, _, path = arg.partition("=")
            if key.lower() == "--user-data-dir" and Path(path) == folder:
                return True
    return False


def _endpoint(child, proc, folder, deadline):
    port_file = folder / "DevToolsActivePort"
    while child.poll() is None and time.monotonic() < deadline:
        if port_file.is_file() and _safe(port_file) and port_file.stat().st_size < 200:
            try:
                port, path = port_file.read_text("ascii").splitlines()
                if port.isdecimal() and re.fullmatch(r"/devtools/browser/[a-f0-9-]{36}", path):
                    # Reject stale or substituted files. Only connect to a local
                    # socket owned by the exact subprocess just launched.
                    listeners = {s.laddr.ip for s in proc.net_connections(kind="tcp")
                                 if s.status == "LISTEN" and s.laddr.port == int(port)}
                    if "127.0.0.1" in listeners and listeners <= {"127.0.0.1", "::1"} and child.poll() is None:
                        return port, path
            except (ValueError, OSError):
                pass
        time.sleep(0.1)
    raise TimeoutError


def _remove_marker(folder, endpoint):
    # Chromium leaves its discovery file behind even after Browser.close.
    # A different marker is never ours to clean up.
    marker = folder / "DevToolsActivePort"
    with contextlib.suppress(OSError, UnicodeError):
        if endpoint and _safe(marker) and marker.stat().st_size < 200:
            if marker.read_text("ascii").splitlines() == list(endpoint):
                marker.unlink()


def _inspect(ws, host, deadline, sections=None, on_max=None):
    seq = 0
    session = None

    def receive(until):
        if time.monotonic() >= until:
            raise TimeoutError
        message = json.loads(ws.recv(timeout=max(0.01, until - time.monotonic())))
        handler = getattr(call, "on_download", None)
        if handler and message.get("method") in ("Browser.downloadWillBegin", "Browser.downloadProgress"):
            fields = ("guid", "frameId", "suggestedFilename", "receivedBytes", "totalBytes", "state")
            handler(message["method"], {k: v for k, v in message.get("params", {}).items() if k in fields})
        return message

    def call(method, **params):
        nonlocal seq
        seq += 1
        request = {"id": seq, "method": method, "params": params}
        if session and not method.startswith("Browser."):
            request["sessionId"] = session
        ws.send(json.dumps(request))
        while True:
            message = receive(deadline)
            if message.get("id") == seq:
                if method == "Browser.setDownloadBehavior" and "result" not in message:
                    raise RuntimeError
                return message.get("result", {})

    if on_max is not None:
        def wait_download(until):
            receive(min(deadline, until))

        call.wait_download = wait_download
        call("Browser.setDownloadBehavior", behavior="deny")
    target = call("Target.createTarget", url="about:blank")["targetId"]
    session = call("Target.attachToTarget", targetId=target, flatten=True)["sessionId"]
    nav = call("Page.navigate", url=SITES[host] + "/")
    if not nav.get("frameId") or nav.get("errorText"):
        return "unavailable"
    expression = _detector(host)
    previous = None
    while time.monotonic() + 0.5 < deadline:
        time.sleep(0.5)
        # Isolate the detector from scripts in the loaded page. Reloads can
        # discard the execution context between calls, so retry on navigation.
        world = call("Page.createIsolatedWorld", frameId=nav["frameId"], worldName="tiit-status")
        if "executionContextId" not in world:
            continue
        result = call("Runtime.evaluate", contextId=world["executionContextId"],
                      expression=expression, returnByValue=True, silent=True)
        status = result.get("result", {}).get("value")
        if host == MAX and type(status) is int and status in (7, 11, 13, 14, 15) and previous == status:
            if on_max is not None:
                return on_max(call, nav["frameId"], deadline)
            if type(sections) is list and not sections:
                sections.extend(name for i, name in enumerate(NAV) if status & (1 << i))
            return "active"
        if host == MAX and status == "active":
            status = "unknown"
        if status in ("active", "login", "ambiguous") and previous == status:
            return status
        previous = status
    return "unknown"


def _check(exe, folder, host, psutil, connect, deadline, sections=None, on_max=None):
    command = [str(exe), f"--user-data-dir={folder}", "--headless=new", "--no-startup-window",
               "--no-first-run", "--no-default-browser-check", "--disable-extensions",
               "--disable-background-mode", "--disable-sync", "--disable-notifications",
               "--disable-background-networking", "--disable-component-update",
               "--remote-debugging-address=127.0.0.1", "--remote-debugging-port=0"]
    child = subprocess.Popen(command, cwd=exe.parent, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, creationflags=subprocess.CREATE_NO_WINDOW)
    endpoint = None
    try:
        proc = psutil.Process(child.pid)
        endpoint = _endpoint(child, proc, folder, min(deadline, time.monotonic() + 8))
        port, path = endpoint
        with socket.create_connection(("127.0.0.1", int(port)), timeout=2) as sock:
            # Verify the accepted connection before sending any protocol data.
            # This also closes the race between the listener check and connect.
            if child.poll() is not None or not any(s.laddr == sock.getpeername() and s.raddr == sock.getsockname()
                                                   for s in proc.net_connections(kind="tcp4")):
                return "unavailable"
            sock.settimeout(None)
            # Hermes may enable verbose root logging. Never propagate a
            # transport trace (including the temporary endpoint) to it.
            silent = logging.Logger("tiit-web-session")
            silent.disabled = True
            with connect("ws://127.0.0.1:" + port + path, sock=sock, proxy=None,
                         open_timeout=2, close_timeout=0.3, max_size=262144, logger=silent) as ws:
                try:
                    return _inspect(ws, host, deadline, sections, on_max)
                finally:
                    # Browser.close flushes session state. No other process is targeted.
                    with contextlib.suppress(Exception):
                        ws.send('{"id":0,"method":"Browser.close"}')
                        child.wait(timeout=2)
    finally:
        cleanup_deadline = deadline + 4
        if child.poll() is None:
            child.kill()
            # Windows requests termination asynchronously. Use the remaining
            # session budget to reap the exact child before releasing the mutex.
            child.wait(timeout=max(0, cleanup_deadline - time.monotonic()))
        _remove_marker(folder, endpoint)
        # A renderer may outlive the parent briefly. Keep the lock until
        # Chromium releases the profile, without signalling any other process.
        until = min(cleanup_deadline, time.monotonic() + 0.8)
        while time.monotonic() < until and _busy(folder, psutil):
            time.sleep(0.05)


def probe(root: Path, host: str, *, sections=None) -> str:
    """Caller checks opt-in before invocation and owns the status file."""
    return _session(root, host, sections=sections)


def _with_max(root: Path, callback):
    """Trusted sibling module only. No browser commands are accepted from chat."""
    if not callable(callback):
        return "blocked"
    return _session(root, MAX, on_max=callback)


def _session(root, host, sections=None, on_max=None):
    if not isinstance(host, str) or host not in SITES:
        return "unknown"
    if os.name != "nt":
        return "unavailable"
    deadline = time.monotonic() + (43 if on_max is not None else 28)
    try:
        folder = _profile(Path(root), host)
        if not folder:
            return "missing"
        import psutil
        from websockets.sync.client import connect
        with _lock(host) as acquired:
            if not acquired or _busy(folder, psutil):
                return "busy"
            exe = _executable()
            if not exe or time.monotonic() + 8 >= deadline:
                return "unavailable"
            return _check(exe, folder, host, psutil, connect, deadline, sections, on_max)
    except TimeoutError:
        return "unknown"
    except Exception:
        return "unavailable"
