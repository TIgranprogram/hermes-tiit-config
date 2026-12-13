"""One explicit local MAX request in a dedicated browser, with no chat logging."""
import contextlib
import os
from pathlib import Path
import re
import runpy
import time

MAX = "web.max.ru"
ORIGIN = "https://" + MAX
SEARCH_PAUSE = 2.5
HISTORY_SCROLLS = 4
HISTORY_SECONDS = 12
FAILURES = {"not_found", "ambiguous", "login", "busy", "unknown", "unavailable", "blocked", "missing"}
CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069\ud800-\udfff\ufeff]")

# The same isolated world persists across steps. Keep the selected DOM nodes
# in that world, never send a conversation ID, URL or markup back to Python.
_SCRIPT = r"""function(origin, step, action, chat, query) {
    if (location.origin !== origin || window.top !== window || !isSecureContext) return 'blocked';
    const all = (el, selector) => [...el.querySelectorAll(selector)];
    const shown = el => el && el.isConnected && el.getClientRects().length &&
        getComputedStyle(el).visibility === 'visible';
    const one = (el, selector) => {
        const nodes = all(el, selector).filter(shown);
        return nodes.length === 1 ? nodes[0] : null;
    };
    const safeButton = el => shown(el) && el.tagName === 'BUTTON' && !el.disabled &&
        !el.closest('a,form') && el.getAttribute('aria-disabled') !== 'true';
    if (step === 'focus') {
        const field = one(document, 'aside .search input.field');
        if (!field) return 'wait';
        if (field.disabled || field.readOnly || field.value || !['text','search'].includes(field.type))
            return 'blocked';
        field.focus();
        if (document.activeElement !== field) return 'blocked';
        globalThis.tiitSearch = field;
        return 'focused';
    }
    if (step === 'open') {
        const input = one(document, 'aside .search input.field');
        if (!input || input !== globalThis.tiitSearch || input.value !== chat) return 'blocked';
        const list = one(document, 'aside .searchResultsList');
        if (!list) return 'not_found';
        const matches = [];
        for (const row of list.children) {
            if (row.matches('.separator')) break;
            if (!row.matches('button.item[aria-haspopup][aria-controls][aria-expanded]')) continue;
            const name = one(row, '.cell .title .name');
            if (name && name.textContent.trim() === chat) matches.push(row);
        }
        if (matches.length !== 1) return matches.length ? 'ambiguous' : 'not_found';
        const button = matches[0];
        if (!safeButton(button)) return 'blocked';
        if (globalThis.tiitCandidate !== button) {
            globalThis.tiitCandidate = button;
            return 'wait';
        }
        if (action === 'history') {
            const previous = one(document, 'main .openedChat');
            const title = previous && one(previous, '.topbar .headerWrapper button.main span.title');
            globalThis.tiitPreviousRows = previous && title?.textContent.trim() !== chat ?
                new Set(all(previous, '.history .messageWrapper').filter(shown)) : null;
        }
        button.click();
        globalThis.tiitOpened = chat;
        return 'opened';
    }
    if (globalThis.tiitOpened !== chat) return 'blocked';
    let selection = action === 'history' ? globalThis.tiitHistory : null;
    const panel = one(document, 'main .openedChat');
    if (!panel) return selection ? 'blocked' : 'wait';
    const title = one(panel, '.topbar .headerWrapper button.main span.title');
    if (!title) return selection ? 'blocked' : 'wait';
    if (title.textContent.trim() !== chat) return 'blocked';
    if (selection && (selection.changed || panel !== selection.panel || title !== selection.title ||
                      location.href !== selection.url || !panel.contains(selection.history))) return 'blocked';
    const rows = all(panel, '.history .messageWrapper').filter(shown);
    if (!rows.length) return 'wait';
    // MAX can nest an inner scrolling history in its layout container. Never
    // combine separate histories (for example a second discussion pane).
    const history = rows[0].closest('.history');
    if (!shown(history) || rows.some(row => row.closest('.history') !== history)) return 'ambiguous';
    let scroller;
    if (action === 'history') {
        if (selection && selection.history !== history) return 'blocked';
        if (globalThis.tiitPreviousRows && rows.some(row => globalThis.tiitPreviousRows.has(row))) return 'wait';
        scroller = selection?.scroller;
        if (scroller && (!panel.contains(scroller) || !scroller.contains(history))) return 'blocked';
        if (!scroller) {
            for (let node = history; panel.contains(node); node = node.parentElement) {
                const style = getComputedStyle(node);
                const range = node.scrollHeight - node.clientHeight;
                if (range <= 0 || !/^(auto|scroll|overlay)$/.test(style.overflowY)) continue;
                scroller ??= node;
                const reverse = style.display.includes('flex') && style.flexDirection === 'column-reverse';
                if (reverse ? node.scrollTop > -range + 0.5 : node.scrollTop > 0.5) {
                    scroller = node;
                    break;
                }
            }
        }
        if (step === 'older') {
            if (!selection) return 'blocked';
            if (!scroller) return 'end';
            const before = scroller.scrollTop;
            scroller.scrollBy({top: -Math.max(1, scroller.clientHeight * 0.85), behavior: 'instant'});
            if (scroller.scrollTop === before) return 'end';
            selection.scroller = scroller;
            selection.scrolledAt = performance.now();
            globalThis.tiitRows = null;
            return 'scrolled';
        }
    }
    if (step === 'collect') {
        // Do not treat a transition between chats as a loaded history.
        const before = globalThis.tiitRows;
        if (!before || before.length !== rows.length || rows.some((row, i) => before[i] !== row)) {
            globalThis.tiitRows = [...rows];
            globalThis.tiitSince = performance.now();
            return 'wait';
        }
        if (performance.now()-globalThis.tiitSince < 900) return 'wait';
        // Reaching the upper edge may trigger an asynchronous prepend.
        if (selection?.scrolledAt && performance.now() - selection.scrolledAt < 1500) return 'wait';
        if (action === 'history' && !selection) {
            selection = {panel, title, history, scroller, url: location.href, changed: false, seen: new Set(), items: []};
            new MutationObserver(() => { selection.changed = true; }).observe(title, {
                subtree: true, childList: true, characterData: true
            });
            globalThis.tiitHistory = selection;
            globalThis.tiitPreviousRows = null;
        }
    }
    rows.sort((a,b) => a.getBoundingClientRect().top - b.getBoundingClientRect().top);
    const date = row => {
        const value = row.querySelector('time[datetime]')?.getAttribute('datetime') || '';
        const found = value.match(/^(\d{4}-\d\d-\d\d)(?:T(\d\d:\d\d))?/);
        if (found) return found[1] + (found[2] ? ' ' + found[2] : '') + ' · ';
        const clock = one(row,'.meta span.text')?.textContent.trim() || '';
        return /^\d\d?:\d\d$/.test(clock) ? clock + ' · ' : '';
    };
    const items = [];
    if (action === 'files' || action === 'download') {
        const candidates = [];
        for (const row of rows) {
            for (const button of all(row,'.bubbleContent .attaches > button.container')) {
                if (!shown(button) || button.closest('.messageWrapper') !== row) continue;
                const name = one(button, ':scope > div.fileIcon + div.title');
                if (!name) continue;
                const label = name.textContent.trim();
                if (action === 'files') {
                    if (label && !/[\\/\x00-\x1f]/.test(label)) items.push(date(row) + label.slice(0,260));
                } else if (label === query) candidates.push(button);
            }
        }
        if (action === 'files') return items.slice(-20);
        if (candidates.length !== 1) return candidates.length ? 'ambiguous' : 'not_found';
        const button = candidates[0];
        if (!safeButton(button) || !one(button, ':scope > div.info.info--interactive')) return 'blocked';
        if (step === 'collect') {
            globalThis.tiitAttachment = button;
            return 'ready';
        }
        if (step !== 'download' || globalThis.tiitAttachment !== button) return 'blocked';
        globalThis.tiitAttachment = null;
        button.click();
        return 'clicked';
    }
    if (step !== 'collect' || !['read','search','history'].includes(action)) return 'blocked';
    const viewport = scroller?.getBoundingClientRect();
    const displayed = viewport ? rows.filter(row => {
        const bounds = row.getBoundingClientRect();
        return bounds.bottom > viewport.top && bounds.top < viewport.bottom;
    }) : rows;
    for (const row of displayed.slice(-100)) {
        const text = one(row, '.bubbleContent > span.text:not(.meta,.author,.name)');
        if (!text || text.closest('.messageWrapper') !== row || text.closest('.meta,.author,.name')) continue;
        const value = text.innerText.replace(/\s+/g,' ').trim();
        if (!value) continue;
        const at = action === 'read' ? 0 : value.toLowerCase().indexOf(query.toLowerCase());
        if (at < 0) continue;
        const start = Math.max(0,at-65);
        const stamp = date(row);
        if (selection) {
            const id = row.getAttribute('data-message-id');
            const datetime = row.querySelector('time[datetime]')?.getAttribute('datetime');
            const key = id ? 'id:' + id : 'text:' + (datetime || stamp) + '\n' + value;
            if (selection.seen.has(key)) continue;
            selection.seen.add(key);
        }
        items.push(stamp + (start ? '…' : '') + value.slice(start,start+280) +
                   (value.length > start+280 ? '…' : ''));
    }
    if (!selection) return items.slice(-10);
    selection.items = [...items, ...selection.items].slice(-10);
    return selection.items;
}"""


def _result(status, items=()):
    return {"status": status if status in FAILURES or status == "ok" else "unknown",
            "items": list(items) if status == "ok" else [], "partial": True}


def _load(name):
    path = Path(__file__).absolute().with_name(name)
    if path.drive.startswith("\\") or not path.is_file() or path.stat().st_nlink != 1:
        raise ValueError
    if any(p.is_symlink() or getattr(p.lstat(), "st_file_attributes", 0) & 0x400
           for p in (path, *path.parents)):
        raise ValueError
    return runpy.run_path(str(path))


def _download(call, frame, operate, name, deadline):
    save = _load("max_files.py")["save"]
    guid = None
    pending = set()
    complete = False
    started = False

    def observe(method, params):
        nonlocal guid, complete
        if method == "Browser.downloadWillBegin":
            if not re.fullmatch(r"[a-fA-F0-9-]{36}", str(params.get("guid"))):
                raise ValueError
            pending.add(params["guid"])
            if guid:
                raise ValueError
            guid = params["guid"]
            if params.get("frameId") != frame or params.get("suggestedFilename") != name:
                raise ValueError
        elif not guid or params.get("guid") != guid:
            raise ValueError
        else:
            if any(params.get(key, 0) > 25 * 1024 * 1024 for key in ("receivedBytes", "totalBytes")):
                raise ValueError
            if params.get("state") not in ("completed", "inProgress"):
                raise ValueError
            complete = params["state"] == "completed"
            if complete:
                pending.discard(guid)

    def cancel():
        call.on_download = None
        for transfer in pending:
            with contextlib.suppress(Exception):
                call("Browser.cancelDownload", guid=transfer)
        if started:
            with contextlib.suppress(Exception):
                call("Browser.setDownloadBehavior", behavior="deny")

    def trigger(staging):
        nonlocal started
        if started:
            raise ValueError
        started = True
        call.on_download = observe
        call("Browser.setDownloadBehavior", behavior="allow", downloadPath=os.fspath(staging), eventsEnabled=True)
        if operate("download") != "clicked":
            raise ValueError
        while not complete:
            call.wait_download(deadline - 2)
        call("Browser.setDownloadBehavior", behavior="deny")

    trigger.cancel = cancel
    try:
        saved = save(name, trigger, deadline - 1)
        if not complete or saved != name:
            return _result("blocked")
        return _result("ok", [name])
    finally:
        cancel()


def _execute(call, frame, deadline, action, chat, query):
    context = call("Page.createIsolatedWorld", frameId=frame, worldName="tiit-max")["executionContextId"]

    def operate(step):
        # User data is sent as structured values, never interpolated into JS.
        result = call("Runtime.callFunctionOn", executionContextId=context, functionDeclaration=_SCRIPT,
                      arguments=[{"value": value} for value in (ORIGIN, step, action, chat, query)],
                      returnByValue=True, silent=True, userGesture=step in ("open", "download"))
        return result.get("result", {}).get("value")

    def wait_for(step, seconds):
        until = min(deadline - 2, time.monotonic() + seconds)
        while time.monotonic() < until:
            state = operate(step)
            if state != "wait":
                return state
            time.sleep(0.3)
        return "unknown"

    if wait_for("focus", 5) != "focused":
        return _result("blocked")
    call("Input.insertText", text=chat)
    time.sleep(SEARCH_PAUSE)
    state = wait_for("open", 5)
    if state != "opened":
        return _result(state if isinstance(state, str) and state in FAILURES else "unknown")
    result = wait_for("collect", 12)
    if action == "history" and isinstance(result, list):
        until = min(deadline - 2, time.monotonic() + HISTORY_SECONDS)
        for _ in range(HISTORY_SCROLLS):
            if time.monotonic() >= until:
                break
            state = operate("older")
            if state == "end":
                break
            if state != "scrolled":
                result = state
                break
            result = wait_for("collect", min(3, until - time.monotonic()))
            if not isinstance(result, list):
                break
    if action == "download" and result == "ready":
        return _download(call, frame, operate, query, deadline)
    if action == "download" or not isinstance(result, list):
        return _result(result if isinstance(result, str) and result in FAILURES else "unknown")
    items = []
    for value in result[:20 if action == "files" else 10]:
        if isinstance(value, str) and value.strip():
            items.append(CONTROL.sub(" ", value[:320]).strip())
    return _result("ok", items)


def run(root: Path, action: str, chat: str, query: str = "") -> dict:
    """Only called after local request and the plugin's background consent check."""
    if (action not in ("read", "files", "search", "download", "history") or
            any(not isinstance(s, str) or s.strip() != s or len(s) > 160 or CONTROL.search(s)
                for s in (chat, query)) or not chat or bool(query) != (action in ("download", "search", "history"))):
        return _result("blocked")
    try:
        web = _load("web_session.py")

        def inspect(call, frame, deadline):
            try:
                return _execute(call, frame, deadline, action, chat, query)
            except (OSError, ValueError):
                return _result("blocked" if action == "download" else "unknown")

        response = web["_with_max"](root, inspect)
        return response if isinstance(response, dict) else _result(response)
    except Exception:
        return _result("unknown")
