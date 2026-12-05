"""voicist-macmini の確認用の command（voicist-see、voicist-click、voicist-log）の本体。"""
import glob
import json
import os
import re
import subprocess
import sys
import time

PEEKABOO = "/run/current-system/sw/bin/peekaboo"


def see(app):
    """app の要素を読み取り、(snapshot の ID, [(要素の ID, 表示する行)]) を返す。"""
    out = subprocess.run([PEEKABOO, "see", "--app", app, "--json"], capture_output=True, text=True).stdout
    data = (json.loads(out).get("data") or {}) if out.strip() else {}
    rows = []
    for e in data.get("ui_elements", []):
        text = " | ".join(str(x) for x in (e.get("role"), e.get("label"), e.get("title"), e.get("value"), e.get("identifier")) if x)
        rows.append((e.get("id"), text + ("" if e.get("is_enabled", True) else " | disabled")))
    return data.get("snapshot_id"), rows


def show(rows, pattern):
    """正規表現に一致する要素を「ID 行」の形で出力する。"""
    for i, text in rows:
        if not pattern or re.search(pattern, text):
            print(i, text)


def cmd_see(app, pattern=None):
    """usage: voicist-see <app> [正規表現]"""
    _, rows = see(app)
    show(rows, pattern)


def cmd_click(app, target, wait=None, timeout="5"):
    """usage: voicist-click <app> <押す要素の正規表現> [押した後に現れるのを待つ正規表現] [秒]"""
    snapshot, rows = see(app)
    hits = [r for r in rows if re.search(target, r[1]) and not r[1].endswith("disabled")]
    buttons = [r for r in hits if r[1].startswith("button")]
    hits = buttons or hits
    if len(hits) != 1:
        show(rows, None)
        sys.exit(f"voicist-click: 「{target}」に一致する押せる要素が {len(hits)} 個ある")
    subprocess.run([PEEKABOO, "click", "--on", hits[0][0], "--snapshot", snapshot, "--foreground"], capture_output=True, check=True)
    before = [r[1] for r in rows]
    end = time.time() + float(timeout)
    while True:
        time.sleep(0.2)
        _, rows = see(app)
        texts = [r[1] for r in rows]
        if any(re.search(wait, t) for t in texts) if wait else texts != before:
            break
        if time.time() > end:
            show(rows, None)
            sys.exit(f"voicist-click: 押した後、{timeout} 秒たっても" + (f"「{wait}」が現れない" if wait else "画面が変わらない"))
    show(rows, wait)


def cmd_log(name, start="0", pattern=None, wait=None):
    """usage: voicist-log <Voim|Voim Dev> [何行目より後か] [正規表現] [現れるまで待つ秒]"""
    path = sorted(glob.glob(os.path.expanduser(f"~/Library/Logs/{name}/frontend-*.jsonl")))[-1]
    end = time.time() + float(wait or 0)
    while True:
        found, count = [], 0
        for count, line in enumerate(open(path), 1):
            if count <= int(start):
                continue
            r = json.loads(line)
            attrs = {k: v for k, v in r.items() if k.startswith(("voim.", "http.response", "error"))}
            text = f'{count} {r["timestamp"][11:23]} {r["severity_text"]} {r["event_name"]} {json.dumps(attrs, ensure_ascii=False)}'
            if not pattern or re.search(pattern, text):
                found.append(text)
        if found or time.time() > end:
            break
        time.sleep(0.2)
    print("\n".join(found + [f"lines={count}"]))
    if wait and not found:
        sys.exit(f"voicist-log: {wait} 秒たっても「{pattern}」が見つからない")


if __name__ == "__main__":
    f = {"see": cmd_see, "click": cmd_click, "log": cmd_log}[sys.argv[1]]
    try:
        f(*sys.argv[2:])
    except TypeError:
        sys.exit(f.__doc__)
