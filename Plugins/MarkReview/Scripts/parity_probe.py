#!/usr/bin/env python3
"""MarkReview GUI parity probe：spawn Debug 插件进程，经 loopback HTTP 桥
建窗，再用 System Events / AX（按 unix id 精确定位本进程）走完钉住槽位、
评审列表快捷键、关窗、wait=true 取消与 stdin 退出（A--I 步）。

用法：parity_probe.py [binary-path]
默认二进制：仓库根 build/MarkReviewPlugin/.../Debug 的构建产物。
仅用 Python 标准库。退出码：核心步 A/B/G/H/I 全 PASS 时 0，否则 1。
"""
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
DEFAULT_BIN = ROOT / (
    "build/MarkReviewPlugin/Build/Products/Debug/"
    "MacToolMarkReviewPlugin.app/Contents/MacOS/MacToolMarkReviewPlugin"
)
BUNDLE_ID = "com.mactool.feature.markreview"
SERVER_JSON = Path.home() / ".mark-review" / "server.json"
CORE_STEPS = {"A", "B", "G", "H", "I"}

RESULTS = []  # (step, label, status, evidence)


def record(step, label, status, evidence=""):
    one_line = " ".join(str(evidence).split())
    if len(one_line) > 500:
        one_line = one_line[:500] + "..."
    RESULTS.append((step, label, status, one_line))
    suffix = f" evidence={one_line}" if one_line else ""
    print(f"Step {step} {status}: {label}{suffix}", flush=True)


def short(value, limit=300):
    text = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
    return text[:limit] + ("..." if len(text) > limit else "")


def stderr_tail(path, lines=30):
    try:
        with open(path, "rb") as fh:
            data = fh.read().decode(errors="replace").splitlines()
        return "\n".join(data[-lines:])
    except OSError as e:
        return f"<cannot read stderr log: {e}>"


# ---------------------------------------------------------------- HTTP ---

def http_get(port, path, timeout=5):
    url = f"http://127.0.0.1:{port}{path}"
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            body = resp.read().decode(errors="replace")
            return resp.status, body, ""
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace"), ""
    except Exception as e:  # URLError / timeout: 原样回报
        return None, "", f"{type(e).__name__}: {e}"


def http_post_review(port, payload, timeout=30):
    url = f"http://127.0.0.1:{port}/api/review"
    data = json.dumps(payload, ensure_ascii=False).encode()
    req = urllib.request.Request(
        url, data=data, headers={"Content-Type": "application/json"}, method="POST"
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode(errors="replace"), ""
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace"), ""
    except Exception as e:
        return None, "", f"{type(e).__name__}: {e}"


def health_ok(port):
    status, body, err = http_get(port, "/api/health", timeout=5)
    parsed = None
    try:
        parsed = json.loads(body) if body else None
    except ValueError:
        parsed = None
    ok = status == 200 and isinstance(parsed, dict) and parsed.get("ok") is True
    return ok, f"health status={status} body={body!r} err={err!r}"


# ------------------------------------------------------------------ AX ---

class AXError(Exception):
    pass


def run_osascript(script, timeout=30):
    """多行脚本写临时 .scpt 执行（单条 -e 传多行在本机不可靠，实测如此）。"""
    tmp = tempfile.NamedTemporaryFile(
        mode="w", suffix=".scpt", prefix="parity-probe-", delete=False
    )
    try:
        tmp.write(script)
        tmp.close()
        r = subprocess.run(
            ["osascript", tmp.name], capture_output=True, text=True, timeout=timeout
        )
        return r.returncode, r.stdout, r.stderr
    finally:
        try:
            tmp.close()
        except Exception:
            pass
        try:
            os.unlink(tmp.name)
        except OSError:
            pass


def ax_script(pid, body):
    return (
        'tell application "System Events"\n'
        f"    tell (first process whose unix id is {pid})\n"
        + "".join(f"        {line}\n" for line in body.splitlines())
        + "    end tell\n"
        + "end tell\n"
    )


def ax_run(pid, body, timeout=30):
    rc, out, err = run_osascript(ax_script(pid, body), timeout=timeout)
    return rc, out.strip(), err.strip()


def ax_window_names(pid):
    rc, out, err = ax_run(pid, "get name of every window")
    if rc != 0:
        raise AXError(f"get name of every window rc={rc} stderr={err!r}")
    if not out:
        return []
    return [n.strip() for n in out.split(", ") if n.strip()]


def ax_competing_pids():
    """同 bundle id 的全部进程 unix id（诊断并发实例，如其他 worker 的实例）。"""
    script = (
        'tell application "System Events"\n'
        f'    get unix id of every process whose bundle identifier is "{BUNDLE_ID}"\n'
        "end tell\n"
    )
    rc, out, err = run_osascript(script)
    return rc, out.strip(), err.strip()


def find_window(names, needle):
    for i, name in enumerate(names, start=1):
        if needle in name:
            return i, name
    return None, None


def ax_frame(pid, index):
    rc, out, err = ax_run(pid, f"get {{position, size}} of window {index}")
    if rc != 0:
        raise AXError(f"frame window {index} rc={rc} stderr={err!r}")
    nums = [int(x) for x in out.replace(",", " ").split() if x.lstrip("-").isdigit()]
    if len(nums) < 4:
        raise AXError(f"frame window {index} unparsable output={out!r}")
    return tuple(nums[:4])  # x, y, w, h (AX 左上原点)


def ax_children(pid, path_expr):
    """批量取某元素全部子 UI 元素的 role/description/title/value（单次调用）。

    每行以 tab 分隔四字段；value 含换行/tab 的元素会错行（本探针目标
    元素无此情形），解析按前三字段 + 其余拼回 value 处理。
    """
    body = (
        f"set target to {path_expr}\n"
        "set kids to UI elements of target\n"
        'set outText to ""\n'
        "repeat with k in kids\n"
        '    set r to ""\n'
        '    set dsc to ""\n'
        '    set ttl to ""\n'
        '    set val to ""\n'
        "    try\n"
        "        set r to role of k as text\n"
        "    end try\n"
        "    try\n"
        "        set dsc to description of k as text\n"
        "    end try\n"
        "    try\n"
        "        set ttl to title of k as text\n"
        "    end try\n"
        "    try\n"
        "        set val to value of k as text\n"
        "    end try\n"
        "    set outText to outText & r & (ASCII character 9) & dsc & (ASCII character 9) & ttl & (ASCII character 9) & val & linefeed\n"
        "end repeat\n"
        "return outText"
    )
    rc, out, err = ax_run(pid, body)
    if rc != 0:
        raise AXError(f"children of {path_expr!r} rc={rc} stderr={err!r}")
    children = []
    for line in out.splitlines():
        if not line:
            continue
        parts = line.split("\t")
        while len(parts) < 4:
            parts.append("")
        children.append(
            {
                "role": parts[0].strip(),
                "desc": parts[1].strip(),
                "title": parts[2].strip(),
                "value": "\t".join(parts[3:]).strip(),
            }
        )
    return children


def ax_find(pid, root_path, predicate, max_nodes=160, max_depth=12):
    """DFS：逐节点批量读子元素，先查子元素列表再下钻（钉住按钮在浅层
    WebArea 工具栏组中可很快命中）。返回 (found_entry_or_None, seen, errors)。
    entry = {path, role, desc, title, value}。"""
    seen = []
    errors = []
    stack = [(root_path, 0)]
    visited = 0
    while stack and visited < max_nodes:
        path, depth = stack.pop()
        visited += 1
        try:
            kids = ax_children(pid, path)
        except (AXError, subprocess.TimeoutExpired) as e:
            errors.append(f"{path}: {e}")
            continue
        entries = []
        for i, ch in enumerate(kids, start=1):
            entry = dict(ch)
            entry["path"] = f"UI element {i} of {path}"
            entries.append(entry)
            seen.append(entry)
        for entry in entries:
            if predicate(entry):
                return entry, seen, errors
        if depth < max_depth:
            for entry in reversed(entries):
                stack.append((entry["path"], depth + 1))
    return None, seen, errors


def dump_ax(seen, label, limit=120):
    print(f"--- AX dump ({label}): {len(seen)} elements ---", flush=True)
    for e in seen[:limit]:
        print(
            f"  {e['path']} role={e['role']!r} desc={e['desc']!r} "
            f"title={e['title']!r} value={short(e['value'], 80)!r}",
            flush=True,
        )
    if len(seen) > limit:
        print(f"  ... ({len(seen) - limit} more)", flush=True)


def ax_press(pid, path_expr):
    return ax_run(pid, f'perform action "AXPress" of {path_expr}')


def ax_close_window(pid, index):
    """先按参考做法 click button 1（close）；失败再 AXPress close button 子元素。"""
    rc, out, err = ax_run(pid, f"click button 1 of window {index}")
    if rc == 0:
        return True, f"click button 1 of window {index} rc=0 out={out!r}"
    first_err = f"click button 1 of window {index} rc={rc} stderr={err!r}"
    try:
        kids = ax_children(pid, f"window {index}")
        for i, ch in enumerate(kids, start=1):
            if "close button" in ch["desc"]:
                path = f"UI element {i} of window {index}"
                rc2, out2, err2 = ax_press(pid, path)
                return rc2 == 0, (
                    f"{first_err}; fallback AXPress {path} rc={rc2} "
                    f"out={out2!r} stderr={err2!r}"
                )
    except Exception as e:
        return False, f"{first_err}; fallback lookup failed: {e}"
    return False, f"{first_err}; no close-button child found"


def poll_window(pid, needle, timeout=15):
    """轮询窗口名单找含 needle 的窗，返回 (index, name, names, last_err)。"""
    deadline = time.time() + timeout
    names, last_err = [], ""
    while time.time() < deadline:
        try:
            names = ax_window_names(pid)
        except Exception as e:
            last_err = str(e)
            time.sleep(0.5)
            continue
        idx, name = find_window(names, needle)
        if idx is not None:
            return idx, name, names, ""
        time.sleep(0.5)
    return None, None, names, last_err


def poll_window_gone(pid, needle, timeout=8):
    deadline = time.time() + timeout
    names, last_err = [], ""
    while time.time() < deadline:
        try:
            names = ax_window_names(pid)
        except Exception as e:
            last_err = str(e)
            time.sleep(0.5)
            continue
        _idx, _name = find_window(names, needle)
        if _idx is None:
            return True, names, ""
        time.sleep(0.5)
    return False, names, last_err


# ----------------------------------------------------------------- main ---

def main():
    if len(sys.argv) > 2:
        print("usage: parity_probe.py [binary-path]", file=sys.stderr)
        return 2
    bin_path = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_BIN
    print(f"binary: {bin_path}", flush=True)
    if not bin_path.is_file():
        record("setup", "binary exists", "FAIL", f"not found: {bin_path}")
        return 1

    # 预检：现有 server.json 与同 bundle 进程（并发实例会经 flock 抢桥所有权）
    try:
        initial = SERVER_JSON.read_text().strip()
    except OSError as e:
        initial = f"<{e}>"
    print(f"initial server.json: {initial}", flush=True)
    rc, out, err = ax_competing_pids()
    print(
        f"initial bundle processes (unix id): rc={rc} out={out!r} err={err!r}",
        flush=True,
    )

    errlog = tempfile.NamedTemporaryFile(
        mode="wb", prefix="parity-probe-stderr-", suffix=".log", delete=False
    )
    print(f"stderr log: {errlog.name}", flush=True)
    proc = None
    port = None
    owner_info = None
    frame_before = None
    popover_found = False
    try:
        proc = subprocess.Popen(
            [str(bin_path)],
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=errlog,
        )
        pid = proc.pid
        print(f"spawned pid={pid}", flush=True)

        # 等待 server.json 出现我们的 pid（最多 20 秒）
        deadline = time.time() + 20
        last_info = None
        while time.time() < deadline and owner_info is None:
            if proc.poll() is not None:
                break
            try:
                info = json.loads(SERVER_JSON.read_text())
                last_info = info
                if info.get("pid") == pid:
                    owner_info = info
                    break
            except Exception:
                pass
            time.sleep(0.25)

        # ---- Step A: health
        if owner_info is not None:
            port = owner_info.get("port")
            ok = False
            ev = ""
            for _ in range(5):
                ok, ev = health_ok(port)
                if ok:
                    break
                time.sleep(0.5)
            record(
                "A", "health OK and server.json is ours", "PASS" if ok else "FAIL",
                f"server.json={owner_info} {ev}",
            )
            if not ok:
                port = None if owner_info is None else port
        else:
            record(
                "A", "health OK and server.json is ours", "FAIL",
                f"timeout waiting server.json pid=={pid}; last={last_info!r} "
                f"poll={proc.poll()} competing={ax_competing_pids()!r}",
            )

        if owner_info is None or port is None:
            # 桥所有者不是我们：继续走会打到他人进程，按不可达记录并跳至 I
            for step, label in [
                ("B", "POST wait=false opens ParityPin window (AX)"),
                ("C", "pin button AXPress -> shrink or popover"),
                ("D", "top-left slot AXPress -> 440px at top-left"),
                ("E", "Cmd+Shift+L opens 评审列表 window"),
                ("F", "inbox window close button closes it"),
                ("G", "review window close; process alive + health OK"),
                ("H", "wait=true close window -> cancelled"),
            ]:
                record(step, label, "FAIL",
                       "skipped: bridge not owned by spawned pid "
                       f"(server.json pid != {pid}); targeting it would "
                       "test a competing process")
        else:
            # ---- Step B: wait=false 建窗
            status, body, err_txt = http_post_review(
                port,
                {"content": "# ParityPin\n\nhello parity\n",
                 "title": "ParityPin", "wait_for_review": False},
                timeout=15,
            )
            idx, name, names, ax_err = poll_window(pid, "ParityPin", timeout=15)
            if status == 200 and idx is not None:
                record("B", "POST wait=false opens ParityPin window (AX)", "PASS",
                       f"POST status={status} body={body!r} window[{idx}]={name!r} "
                       f"all={names!r}")
            else:
                record("B", "POST wait=false opens ParityPin window (AX)", "FAIL",
                       f"POST status={status} body={body!r} err={err_txt!r} "
                       f"ax_window={name!r} all={names!r} ax_err={ax_err!r}")
                try:
                    dump_ax(ax_children(pid, f"window {idx}") if idx else [],
                            "step B failure (no window)") if idx else None
                except Exception as e:
                    print(f"AX dump on B failure failed: {e}", flush=True)
            review_idx = idx
            if idx is not None:
                try:
                    frame_before = ax_frame(pid, idx)
                    print(f"frame before pin: x,y,w,h={frame_before}", flush=True)
                except Exception as e:
                    print(f"frame before pin failed: {e}", flush=True)

            # ---- Step C: 钉住按钮 -> 收缩或弹层
            def is_pin(e):
                return ("Button" in e["role"]
                        and ("钉住" in e["desc"] or "钉住" in e["title"]))

            pin_entry, pin_seen = None, []
            if review_idx is not None:
                cur_idx, _n, _all, _e = poll_window(pid, "ParityPin", timeout=5)
                review_idx = cur_idx or review_idx
                try:
                    pin_entry, pin_seen, pin_errs = ax_find(
                        pid, f"window {review_idx}", is_pin, max_nodes=160)
                except Exception as e:
                    pin_errs = [str(e)]
                    print(f"pin search failed: {e}", flush=True)
                buttons = [e for e in pin_seen if "Button" in e["role"]]
                print("--- buttons seen during pin search ---", flush=True)
                for e in buttons:
                    print(f"  {e['path']} role={e['role']!r} desc={e['desc']!r} "
                          f"title={e['title']!r} value={e['value']!r}", flush=True)
                if pin_entry is None:
                    dump_ax(pin_seen, "pin search failure")
                    print(f"pin search errors: {pin_errs[:5]}", flush=True)
            if pin_entry is None:
                record("C", "pin button AXPress -> shrink or popover", "FAIL",
                       "pin button (role containing Button, desc/title containing "
                       "钉住) not found via AX DFS")
            else:
                print(f"pin element: {pin_entry}", flush=True)
                rc, out, err = ax_press(pid, pin_entry["path"])
                press_ev = (f"AXPress {pin_entry['path']} role={pin_entry['role']!r} "
                            f"desc={pin_entry['desc']!r} rc={rc} out={out!r} "
                            f"stderr={err!r}")
                if rc != 0:
                    # 路径可能在查找与按下之间变动，重找一次再按
                    time.sleep(0.5)
                    retry, _s, _e2 = ax_find(pid, f"window {review_idx}", is_pin,
                                              max_nodes=160)
                    if retry is not None:
                        rc, out, err = ax_press(pid, retry["path"])
                        press_ev += (f"; retry AXPress {retry['path']} rc={rc} "
                                     f"out={out!r} stderr={err!r}")
                        pin_entry = retry
                observed = ""
                frame_after = None
                slot_seen = []
                for _attempt in range(3):
                    cur_idx, _n, _all, _e = poll_window(pid, "ParityPin", timeout=3)
                    if cur_idx is None:
                        break
                    review_idx = cur_idx
                    try:
                        frame_after = ax_frame(pid, cur_idx)
                    except Exception as e:
                        print(f"frame after pin failed: {e}", flush=True)
                    if frame_after is not None and frame_after[2] <= 500:
                        observed = f"shrink width={frame_after[2]}"
                        break
                    def has_left_top(e):
                        blob = f"{e['desc']} {e['title']} {e['value']}"
                        return "左上" in blob
                    slot_entry, slot_seen, slot_errs = ax_find(
                        pid, f"window {cur_idx}", has_left_top, max_nodes=160)
                    if slot_entry is not None:
                        popover_found = True
                        observed = (f"popover element path={slot_entry['path']} "
                                    f"role={slot_entry['role']!r} "
                                    f"title={slot_entry['title']!r} "
                                    f"value={slot_entry['value']!r}")
                        break
                    time.sleep(1.0)
                if rc == 0 and observed:
                    record("C", "pin button AXPress -> shrink or popover", "PASS",
                           f"{press_ev}; observed={observed}; "
                           f"frame_before={frame_before} frame_after={frame_after}")
                else:
                    record("C", "pin button AXPress -> shrink or popover", "FAIL",
                           f"{press_ev}; observed={observed or 'none'}; "
                           f"frame_before={frame_before} frame_after={frame_after}")
                    dump_ax(slot_seen, "step C failure: no 左上 / no shrink")
            if not popover_found and pin_entry is not None:
                print("Step D precondition: no popover observed -> D skipped",
                      flush=True)

            # ---- Step D: 弹层左上槽位（仅 popover 时）
            if popover_found:
                def is_left_top_button(e):
                    return ("Button" in e["role"]
                            and ("左上" in e["desc"] or "左上" in e["title"]
                                 or "左上" in e["value"]))
                cur_idx, _n, _all, _e = poll_window(pid, "ParityPin", timeout=5)
                review_idx = cur_idx or review_idx
                slot_entry, slot_seen, _errs = (None, [], [])
                if review_idx is not None:
                    slot_entry, slot_seen, _errs = ax_find(
                        pid, f"window {review_idx}", is_left_top_button,
                        max_nodes=160)
                if slot_entry is None:
                    dump_ax(slot_seen, "step D: 左上 button not found")
                    record("D", "top-left slot AXPress -> 440px at top-left",
                           "FAIL", "左上 button not found via AX DFS (popover seen in C)")
                else:
                    rc, out, err = ax_press(pid, slot_entry["path"])
                    ev = (f"AXPress {slot_entry['path']} role={slot_entry['role']!r} "
                          f"title={slot_entry['title']!r} rc={rc} out={out!r} "
                          f"stderr={err!r}")
                    if rc != 0:
                        record("D", "top-left slot AXPress -> 440px at top-left",
                               "FAIL", ev)
                    else:
                        last_frame, ok_d = None, False
                        deadline = time.time() + 10
                        while time.time() < deadline:
                            ci, _nn, _aa, _ee = poll_window(pid, "ParityPin",
                                                             timeout=2)
                            if ci is None:
                                break
                            try:
                                last_frame = ax_frame(pid, ci)
                            except Exception as e:
                                ev += f"; frame err={e}"; break
                            x, y, w, _h = last_frame
                            if abs(w - 440) <= 20 and x < 100 and y < 100:
                                ok_d = True
                                break
                            time.sleep(0.7)
                        record("D", "top-left slot AXPress -> 440px at top-left",
                               "PASS" if ok_d else "FAIL",
                               f"{ev}; final frame x,y,w,h={last_frame}")
            else:
                record("D", "top-left slot AXPress -> 440px at top-left", "SKIP",
                       "only run when popover appeared in step C")

            # ---- Step E: Cmd+Shift+L -> 评审列表
            # 该快捷键是插件 Window 菜单的 keyEquivalent（MarkReviewMain.swift），
            # 只对当前活动 app 生效，故先把本进程置前台再发键（仍为 System
            # Events keystroke）；置前台失败也继续发键并原样记录。
            act_rc, act_out, act_err = ax_run(pid, "set frontmost to true")
            script = (
                'tell application "System Events"\n'
                '    keystroke "l" using {command down, shift down}\n'
                "end tell\n"
            )
            rc, out, err = run_osascript(script)
            e_ev = (
                f"set frontmost rc={act_rc} out={act_out!r} stderr={act_err!r}; "
                f"keystroke rc={rc} out={out.strip()!r} stderr={err.strip()!r}"
            )
            if rc != 0:
                record("E", "Cmd+Shift+L opens 评审列表 window", "FAIL",
                       f"{e_ev} (accessibility/keystroke failure, verbatim)")
            else:
                idx_e, name_e, names_e, ax_err_e = poll_window(
                    pid, "评审列表", timeout=6)
                if idx_e is not None:
                    record("E", "Cmd+Shift+L opens 评审列表 window", "PASS",
                           f"{e_ev}; window[{idx_e}]={name_e!r} all={names_e!r}")
                else:
                    record("E", "Cmd+Shift+L opens 评审列表 window", "FAIL",
                           f"{e_ev}; no 评审列表 window within 6s all={names_e!r} "
                           f"ax_err={ax_err_e!r}")

            # ---- Step F: 关评审列表窗
            idx_f, name_f, names_f, _ = poll_window(pid, "评审列表", timeout=2)
            if idx_f is None:
                record("F", "inbox window close button closes it", "SKIP",
                       f"no 评审列表 window present; all={names_f!r}")
            else:
                ok_close, close_ev = ax_close_window(pid, idx_f)
                gone, names_after, ax_err_f = poll_window_gone(
                    pid, "评审列表", timeout=8)
                record("F", "inbox window close button closes it",
                       "PASS" if (ok_close and gone) else "FAIL",
                       f"{close_ev}; gone={gone} all={names_after!r} "
                       f"ax_err={ax_err_f!r}")

            # ---- Step G: 关审阅窗，进程须仍活 + health
            idx_g, name_g, names_g, _ = poll_window(pid, "ParityPin", timeout=3)
            if idx_g is None:
                record("G", "review window close; process alive + health OK",
                       "FAIL", f"ParityPin window not found before close; "
                               f"all={names_g!r}")
            else:
                ok_close, close_ev = ax_close_window(pid, idx_g)
                gone, names_after, ax_err_g = poll_window_gone(
                    pid, "ParityPin", timeout=8)
                alive = proc.poll() is None
                _ok_h, health_ev = health_ok(port) if alive else (False, "not alive")
                ok_g = ok_close and gone and alive and _ok_h
                record("G", "review window close; process alive + health OK",
                       "PASS" if ok_g else "FAIL",
                       f"{close_ev}; gone={gone} all={names_after!r} "
                       f"poll={proc.poll()} {health_ev} ax_err={ax_err_g!r}")

            # ---- Step H: wait=true 关窗 -> cancelled
            box = {}

            def do_wait_review():
                st, bd, er = http_post_review(
                    port,
                    {"content": "# ParityWait\n\nwaiting\n",
                     "title": "ParityWait", "wait_for_review": True},
                    timeout=40,
                )
                box.update(status=st, body=bd, err=er)

            th = threading.Thread(target=do_wait_review, daemon=True)
            th.start()
            idx_h, name_h, names_h, ax_err_h = poll_window(
                pid, "ParityWait", timeout=15)
            if idx_h is None:
                record("H", "wait=true close window -> cancelled", "FAIL",
                       f"ParityWait window never appeared; all={names_h!r} "
                       f"ax_err={ax_err_h!r} thread_alive={th.is_alive()}")
            else:
                ok_close, close_ev = ax_close_window(pid, idx_h)
                th.join(timeout=20)
                body = box.get("body", "")
                parsed = None
                try:
                    parsed = json.loads(body) if body else None
                except ValueError:
                    parsed = None
                ok_h = (ok_close and not th.is_alive()
                        and isinstance(parsed, dict)
                        and parsed.get("status") == "cancelled")
                record("H", "wait=true close window -> cancelled",
                       "PASS" if ok_h else "FAIL",
                       f"{close_ev}; thread_alive={th.is_alive()} "
                       f"resp_status={box.get('status')} body={body!r} "
                       f"err={box.get('err')!r}")

        # ---- Step I: 关 stdin 退出 0
        try:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
        except Exception as e:
            print(f"closing stdin failed: {e}", flush=True)
        try:
            rc_i = proc.wait(timeout=15)
            record("I", "close stdin -> process exits 0",
                   "PASS" if rc_i == 0 else "FAIL", f"exit code={rc_i}")
        except subprocess.TimeoutExpired:
            record("I", "close stdin -> process exits 0", "FAIL",
                   "timeout 15s after stdin close; poll=None")
    except Exception:
        print("UNEXPECTED EXCEPTION:\n" + traceback.format_exc(), flush=True)
        record("?", "unexpected exception", "FAIL", "see traceback above")
    finally:
        # 无论成败都清理本进程
        if proc is not None and proc.poll() is None:
            print("cleanup: terminating spawned process", flush=True)
            try:
                if proc.stdin and not proc.stdin.closed:
                    proc.stdin.close()
            except Exception:
                pass
            try:
                proc.terminate()
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)
            except OSError as e:
                print(f"cleanup failed: {e}", flush=True)
        errlog.close()
        tail = stderr_tail(errlog.name)
        if tail:
            print(f"--- stderr tail ({errlog.name}) ---\n{tail}", flush=True)

    print("--- SUMMARY ---", flush=True)
    print(f"{'Step':<6} {'Result':<7} Label", flush=True)
    for step, label, status, evidence in RESULTS:
        print(f"{step:<6} {status:<7} {label} | {evidence}", flush=True)
    by_step = {s: st for s, _l, st, _e in RESULTS}
    core_ok = all(by_step.get(s) == "PASS" for s in CORE_STEPS)
    print(f"core steps A/B/G/H/I all PASS: {core_ok}", flush=True)
    return 0 if core_ok else 1


if __name__ == "__main__":
    sys.exit(main())
