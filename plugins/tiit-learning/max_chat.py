"""One explicit local MAX request in a dedicated browser, with no chat logging."""
import contextlib
from datetime import date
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
PERIOD_SECONDS = 11.5
PERIOD_SEARCH_PAUSE = 0.9
PERIOD_LIMIT = 100
FAILURES = {"not_found", "ambiguous", "login", "busy", "unknown", "unavailable", "blocked", "missing"}
CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069\ud800-\udfff\ufeff]")

# The same isolated world persists across steps. Keep the selected DOM nodes
# in that world, never send a conversation ID, URL or markup back to Python.
_SCRIPT = r"""function(origin, step, action, chat, query, start, end, limit) {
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
    const period = action === 'period';
    const scrolling = period || action === 'history';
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
        if (scrolling) {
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
    let selection = scrolling ? globalThis.tiitHistory : null;
    const panel = one(document, 'main .openedChat');
    if (!panel) return selection ? 'blocked' : 'wait';
    const title = one(panel, '.topbar .headerWrapper button.main span.title');
    if (!title) return selection ? 'blocked' : 'wait';
    if (title.textContent.trim() !== chat) return 'blocked';
    if (selection && (selection.changed || panel !== selection.panel || title !== selection.title ||
                      location.href !== selection.url || !panel.contains(selection.history) ||
                      (selection.scroller && !panel.contains(selection.scroller)))) return 'blocked';
    if (step === 'verify') return selection ? 'verified' : 'blocked';
    const rows = all(panel, '.history .messageWrapper').filter(shown);
    if (!rows.length) return 'wait';
    // MAX can nest an inner scrolling history in its layout container. Never
    // combine separate histories (for example a second discussion pane).
    const history = rows[0].closest('.history');
    if (!shown(history) || rows.some(row => row.closest('.history') !== history)) return 'ambiguous';
    let scroller;
    if (scrolling) {
        if (selection && selection.history !== history) return 'blocked';
        if (globalThis.tiitPreviousRows && rows.some(row => globalThis.tiitPreviousRows.has(row))) return 'wait';
        scroller = selection?.scroller;
        if (scroller && (!panel.contains(scroller) || !rows.every(row => scroller.contains(row)))) return 'blocked';
        if (!scroller) {
            const inner = all(history, '.scrollListScrollable').filter(node =>
                shown(node) && rows.every(row => node.contains(row)));
            if (inner.length > 1) return 'ambiguous';
            scroller = inner[0];
            for (let node = history; !inner.length && panel.contains(node); node = node.parentElement) {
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
            const height = scroller.clientHeight;
            const distance = period ? Math.min(height * 3.5, Math.max(height * 0.8, scroller.scrollHeight * 0.58)) :
                Math.max(1, height * 0.85);
            scroller.scrollBy({top: -distance, behavior: 'instant'});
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
        if (performance.now()-globalThis.tiitSince < (period ? 200 : 900)) return 'wait';
        // Reaching the upper edge may trigger an asynchronous prepend.
        if (selection?.scrolledAt && performance.now() - selection.scrolledAt < (period ? 1350 : 1500)) return 'wait';
        if (scrolling && !selection) {
            selection = {panel, title, history, scroller, url: location.href, changed: false, seen: new Set(), items: []};
            if (period) {
                const style = scroller && getComputedStyle(scroller);
                const reverse = style && style.display.includes('flex') && style.flexDirection === 'column-reverse';
                const bottom = scroller && (reverse ? Math.abs(scroller.scrollTop) <= 1 :
                    scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop <= 1);
                selection.uncertain = !bottom;
            }
            new MutationObserver(() => { selection.changed = true; }).observe(title, {
                subtree: true, childList: true, characterData: true
            });
            globalThis.tiitHistory = selection;
            globalThis.tiitPreviousRows = null;
        }
    }
    const clock = row => one(row, '.meta span.text')?.textContent.trim() || '';
    const date = row => {
        const value = row.querySelector('time[datetime]')?.getAttribute('datetime') || '';
        const found = value.match(/^(\d{4}-\d\d-\d\d)(?:T(\d\d:\d\d))?/);
        if (found) return found[1] + (found[2] ? ' ' + found[2] : '') + ' · ';
        const time = clock(row);
        return /^\d\d?:\d\d$/.test(time) ? time + ' · ' : '';
    };
    const attachments = row => all(row, '.bubbleContent .attaches > button.container').flatMap(button => {
        if (!shown(button) || button.closest('.messageWrapper') !== row) return [];
        const name = one(button, ':scope > div.fileIcon + div.title');
        const label = name?.textContent.trim();
        return label ? [{button, label}] : [];
    });
    const safeLabel = label => !/[\\/\x00-\x1f]/.test(label);
    const message = row => {
        const text = one(row, '.bubbleContent > span.text:not(.meta,.author,.name)');
        return text && text.closest('.messageWrapper') === row && !text.closest('.meta,.author,.name') ?
            text.innerText.replace(/\s+/g, ' ').trim() : '';
    };
    const fold = value => value.toLowerCase().replace(/ё/g, 'е');
    const term = fold(query);
    const invoice = /(?<!\p{L})(?:счет(?:ами|ах|ам|ом|ов|а|у|е|ы)?|invoice(?:s)?|schet(?:a|y|ov)?)(?!\p{L})/u;
    const invoiceQuery = term && invoice.exec(term)?.[0] === term;
    const find = value => invoiceQuery ? (invoice.exec(fold(value))?.index ?? -1) : fold(value).indexOf(term);
    const snippet = (value, at) => {
        const from = Math.max(0, at - 65);
        return (from ? '…' : '') + value.slice(from, from + 280) + (value.length > from + 280 ? '…' : '');
    };
    if (period) {
        if (step !== 'collect' || !selection) return 'blocked';
        return collectPeriod();
    }
    rows.sort((a,b) => a.getBoundingClientRect().top - b.getBoundingClientRect().top);
    const items = [];
    if (action === 'files' || action === 'download') {
        const candidates = [];
        for (const row of rows) {
            for (const {button, label} of attachments(row)) {
                if (action === 'files') {
                    if (safeLabel(label)) items.push(date(row) + label.slice(0,260));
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
    for (const row of displayed) {
        const value = message(row);
        const at = action === 'read' ? 0 : find(value);
        const stamp = date(row);
        const id = row.getAttribute('data-message-id');
        const datetime = row.querySelector('time[datetime]')?.getAttribute('datetime');
        const append = (kind, raw, rendered, occurrence = 0) => {
            if (selection) {
                const key = JSON.stringify([kind, id || datetime || stamp, id || raw, occurrence]);
                if (selection.seen.has(key)) return;
                selection.seen.add(key);
            }
            items.push(stamp + rendered);
        };
        if (value && at >= 0) append('text', value, snippet(value, at));
        if (action !== 'read') {
            attachments(row).forEach(({label}, index) => {
                if (safeLabel(label) && find(label) >= 0) append('file', label, label.slice(0,260), index);
            });
        }
    }
    if (!selection) return items.slice(-10);
    selection.items = [...items, ...selection.items].slice(-10);
    return selection.items;

    function collectPeriod() {
        const months = 'января февраля марта апреля мая июня июля августа сентября октября ноября декабря'.split(' ');
        const pad = value => String(value).padStart(2, '0');
        const iso = (year, month, day) => `${year}-${pad(month)}-${pad(day)}`;
        const today = new Date();
        let anchor = selection.newestDay || iso(today.getFullYear(), today.getMonth() + 1, today.getDate());
        const dateOf = separator => {
            const label = (separator.innerText || '').trim().toLowerCase().replace(/\s+/g, ' ');
            if (label === 'сегодня' || label === 'вчера') {
                const day = new Date(today);
                if (label === 'вчера') day.setDate(day.getDate() - 1);
                return iso(day.getFullYear(), day.getMonth() + 1, day.getDate());
            }
            const match = label.match(/^(\d{1,2}) ([а-я]+)(?: (\d{4})(?: г\.?)?)?$/u);
            if (!match) return '';
            const month = months.indexOf(match[2]) + 1;
            if (!month) return '';
            const day = Number(match[1]);
            let year = Number(match[3] || anchor.slice(0, 4));
            if (!match[3] && iso(year, month, day) > anchor) year--;
            const max = new Date(Date.UTC(year, month, 0)).getUTCDate();
            return day >= 1 && day <= max ? iso(year, month, day) : '';
        };

        const ordered = all(scroller || history, '.messageWrapper,.capsuleSeparator').reverse();
        const rowSet = new Set(rows);
        const dated = [];
        let pending = [];
        let newestDay = '';
        let crossed = false;
        selection.days ??= new WeakMap();
        for (const node of ordered) {
            if (rowSet.has(node)) {
                pending.push(node);
            } else if (node.matches('.capsuleSeparator') && node.closest('.history') === history && shown(node)) {
                const day = dateOf(node);
                if (!day) {
                    if (pending.length) selection.uncertain = true;
                    for (const row of pending) dated.push([row, '']);
                    pending = [];
                    continue;
                }
                if (day > anchor && newestDay) selection.uncertain = true;
                anchor = day;
                newestDay ||= day;
                crossed ||= day < start;
                for (const row of pending) {
                    selection.days.set(row, day);
                    dated.push([row, day]);
                }
                pending = [];
            }
        }
        selection.newestDay = newestDay || selection.newestDay;
        for (const row of pending) {
            const datetime = row.querySelector('time[datetime]')?.getAttribute('datetime') || '';
            const day = selection.days.get(row) || datetime.match(/^\d{4}-\d\d-\d\d(?=T|$)/)?.[0] || '';
            dated.push([row, day]);
            crossed ||= Boolean(day && day < start);
        }

        const counts = new Map();
        const page = new Set(rows);
        let undated = false;
        let capped = false;
        for (const [row, day] of dated) {
            const rawTime = clock(row);
            const time = /^(?:[01]?\d|2[0-3]):[0-5]\d$/.test(rawTime) ? rawTime.padStart(5, '0') : '';
            const value = message(row);
            const labels = attachments(row).map(file => file.label).filter(safeLabel);
            const id = row.getAttribute('data-message-id');
            const signature = JSON.stringify([day, time, value, labels]);
            const occurrence = counts.get(signature) || 0;
            counts.set(signature, occurrence + 1);
            const key = id ? 'id:' + id : JSON.stringify([signature, occurrence]);
            if (id || (day && (time || value || labels.length))) page.add(key);
            if (day && (day < start || day > end)) continue;
            const at = find(value);
            const matches = labels.filter(label => find(label) >= 0).map(label => ['Файл', label.slice(0,260)]);
            if (value && at >= 0) matches.push(['Текст', snippet(value, at)]);
            if (!matches.length) continue;
            if (!day || !time) {
                // Once we reach an earlier date, an undated prefix lies outside
                // the requested interval. A match without a clock is still incomplete.
                undated ||= Boolean(day || !crossed);
                continue;
            }
            if (selection.seen.has(key)) continue;
            selection.seen.add(key);
            for (const [kind, output] of matches) {
                if (selection.items.length === limit) {
                    capped = true;
                    break;
                }
                const stamp = day.split('-').reverse().join('.') + ' ' + time;
                selection.items.push([day + ' ' + time, `${stamp} · ${kind} · ${output}`]);
            }
            if (capped) break;
        }
        if (selection.page && ![...page].some(key => selection.page.has(key))) selection.uncertain = true;
        selection.page = page;
        const items = [...selection.items].sort((a, b) => a[0].localeCompare(b[0])).map(item => item[1]);
        return {items, done: crossed || capped, partial: !crossed || capped || undated || selection.uncertain};
    }
}"""


def _result(status, items=(), partial=True):
    return {"status": status if status in FAILURES or status == "ok" else "unknown",
            "items": list(items) if status == "ok" else [], "partial": partial}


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


def _execute(call, frame, deadline, action, chat, query, start="", end=""):
    context = call("Page.createIsolatedWorld", frameId=frame, worldName="tiit-max")["executionContextId"]
    period = action == "period"
    until = min(deadline - 2, time.monotonic() + PERIOD_SECONDS) if period else deadline - 2
    dates = (start, end, PERIOD_LIMIT) if period else ()

    def operate(step):
        # User data is sent as structured values, never interpolated into JS.
        result = call("Runtime.callFunctionOn", executionContextId=context, functionDeclaration=_SCRIPT,
                      arguments=[{"value": value} for value in (ORIGIN, step, action, chat, query, *dates)],
                      returnByValue=True, silent=True, userGesture=step in ("open", "download"))
        return result.get("result", {}).get("value")

    def wait_for(step, seconds):
        stop = min(until, time.monotonic() + seconds)
        state = "wait"
        while time.monotonic() < stop:
            state = operate(step)
            if state != "wait" and not (period and step == "open" and state == "not_found"):
                return state
            time.sleep(min(0.3, max(0, stop - time.monotonic())))
        return state if period else "unknown"

    if wait_for("focus", 5) != "focused":
        return _result("blocked")
    call("Input.insertText", text=chat)
    time.sleep(min(PERIOD_SEARCH_PAUSE, SEARCH_PAUSE) if period else SEARCH_PAUSE)
    state = wait_for("open", 2.5 - PERIOD_SEARCH_PAUSE if period else 5)
    if state != "opened":
        return _result(state if isinstance(state, str) and state in FAILURES else "unknown")
    result = wait_for("collect", 12)
    if period:
        while isinstance(result, dict) and not result.get("done") and time.monotonic() < until:
            state = operate("older")
            if state == "end":
                break
            if state not in ("scrolled", "wait"):
                result = state
                break
            page = wait_for("collect", 3)
            if page == "wait":
                if operate("verify") != "verified":
                    return _result("blocked")
                break
            result = page
    if action == "history" and isinstance(result, list):
        history_until = min(until, time.monotonic() + HISTORY_SECONDS)
        for _ in range(HISTORY_SCROLLS):
            if time.monotonic() >= history_until:
                break
            state = operate("older")
            if state == "end":
                break
            if state != "scrolled":
                result = state
                break
            result = wait_for("collect", min(3, history_until - time.monotonic()))
            if not isinstance(result, list):
                break
    if action == "download" and result == "ready":
        return _download(call, frame, operate, query, deadline)
    partial = True
    if period and isinstance(result, dict):
        partial = result.get("partial") is not False
        result = result.get("items")
    if action == "download" or not isinstance(result, list):
        return _result(result if isinstance(result, str) and result in FAILURES else "unknown")
    items = []
    limit = PERIOD_LIMIT if period else 20 if action == "files" else 10
    for value in result[:limit]:
        if isinstance(value, str) and value.strip():
            items.append(CONTROL.sub(" ", value[:320]).strip())
    return _result("ok", items, partial)


def run(root: Path, action: str, chat: str, query: str = "", start: str = "", end: str = "") -> dict:
    """Only called after local request and the plugin's background consent check."""
    if (action not in ("read", "files", "search", "download", "history", "period") or
            any(not isinstance(s, str) or s.strip() != s or len(s) > 160 or CONTROL.search(s)
                for s in (chat, query)) or not chat or
            bool(query) != (action in ("download", "search", "history", "period"))):
        return _result("blocked")
    if action == "period":
        try:
            if (not all(isinstance(day, str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", day)
                        for day in (start, end)) or date.fromisoformat(start) > date.fromisoformat(end)):
                return _result("blocked")
        except ValueError:
            return _result("blocked")
    elif start != "" or end != "":
        return _result("blocked")
    try:
        web = _load("web_session.py")

        def inspect(call, frame, deadline):
            try:
                return _execute(call, frame, deadline, action, chat, query, start, end)
            except (OSError, ValueError):
                return _result("blocked" if action == "download" else "unknown")

        response = web["_with_max"](root, inspect)
        return response if isinstance(response, dict) else _result(response)
    except Exception:
        return _result("unknown")
