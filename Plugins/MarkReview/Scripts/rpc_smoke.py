#!/usr/bin/env python3
"""假宿主冒烟（MR-19）：spawn MarkReview 插件进程，经 Content-Length 帧走完
initialize -> activate -> command.execute(status) -> command.execute(open)
-> deactivate -> 关 stdin 退出。

验证点（当前 Phase 实现）：
- status 真返回 running/windows/pending；
- open 真实建窗并返回 {label, opened}（窗口在冒烟期间短暂出现，随进程退出销毁）；
- 退出码 0 且 stdout 每字节都是合法帧（无杂讯）。

用法：rpc_smoke.py [binary-path]
默认二进制：相对仓库根的 Debug 构建产物（脚本位于 Plugins/MarkReview/Scripts/）。
仅用 Python 标准库。
"""
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
DEFAULT_BIN = ROOT / (
    "build/MarkReviewPlugin/Build/Products/Debug/"
    "MacToolMarkReviewPlugin.app/Contents/MacOS/MacToolMarkReviewPlugin"
)
BIN = sys.argv[1] if len(sys.argv) > 1 else str(DEFAULT_BIN)
PLUGIN_ID = "com.mactool.feature.markreview"
EXPECTED_COMMANDS = {
    PLUGIN_ID + ".open",
    PLUGIN_ID + ".review",
    PLUGIN_ID + ".inbox",
    PLUGIN_ID + ".status",
}
SID = "smoke-session-1"
GEN = "smoke-gen-1"
MAX_HEADER_BYTES = 8192
MAX_FRAME_BYTES = 1048576


class SmokeFailure(AssertionError):
    pass


def check(condition, label, detail=""):
    if not condition:
        raise SmokeFailure(f"{label} failed" + (f": {detail}" if detail else ""))
    print(f"PASS: {label}" + (f" ({detail})" if detail else ""), flush=True)


def short(value, limit=400):
    text = json.dumps(value, ensure_ascii=False)
    return text[:limit] + ("..." if len(text) > limit else "")


def frame(body: dict) -> bytes:
    payload = json.dumps(body, separators=(",", ":")).encode()
    return b"Content-Length: %d\r\n\r\n" % len(payload) + payload


class Reader(threading.Thread):
    """严格帧解析器（docs/plugin-sdk-protocol.md 第 6 节）：

    每帧头部只允许恰好一个 Content-Length（大小写不敏感，值须为正整数
    且不超过额度）；正文须为严格 UTF-8 的单个 JSON 对象。任何杂讯、
    坏头、半帧都记入 parse_errors / leftover，绝不静默吞掉。
    """

    def __init__(self, fd):
        super().__init__(daemon=True)
        self.fd = fd
        self.frames = []
        self.parse_errors = []
        self.leftover = b""
        self.total_bytes = 0
        self.err = None

    def _fatal(self, buf, message):
        self.parse_errors.append(message)
        self.leftover = buf
        return

    def run(self):
        buf = b""
        try:
            while True:
                chunk = os.read(self.fd, 65536)
                if not chunk:
                    break
                self.total_bytes += len(chunk)
                buf += chunk
                while True:
                    idx = buf.find(b"\r\n\r\n")
                    if idx < 0:
                        if len(buf) > MAX_HEADER_BYTES:
                            self._fatal(
                                buf,
                                "frame header exceeds %d bytes without "
                                "terminator: %r" % (MAX_HEADER_BYTES, buf[:80]),
                            )
                            return
                        break
                    if idx > MAX_HEADER_BYTES:
                        self._fatal(
                            buf,
                            "frame header exceeds %d bytes: %r"
                            % (MAX_HEADER_BYTES, buf[:80]),
                        )
                        return
                    try:
                        header_text = buf[:idx].decode("ascii")
                    except UnicodeDecodeError as e:
                        self._fatal(buf, f"frame header is not ASCII: {e}")
                        return
                    lengths = []
                    bad = None
                    for line in header_text.split("\r\n"):
                        if ":" not in line:
                            bad = f"invalid frame header line: {line!r}"
                            break
                        name, value = line.split(":", 1)
                        if name.strip().lower() != "content-length":
                            bad = (
                                "unexpected frame header (1.0 only allows "
                                f"Content-Length): {line!r}"
                            )
                            break
                        lengths.append(value.strip())
                    if bad is not None:
                        self._fatal(buf, bad)
                        return
                    if len(lengths) != 1:
                        self._fatal(
                            buf,
                            f"expected exactly one Content-Length header, "
                            f"got {len(lengths)}: {header_text!r}",
                        )
                        return
                    raw = lengths[0]
                    if not raw.isdigit():
                        self._fatal(buf, f"invalid Content-Length value: {raw!r}")
                        return
                    n = int(raw)
                    if n <= 0 or n > MAX_FRAME_BYTES:
                        self._fatal(
                            buf,
                            f"Content-Length {n} out of range "
                            f"1..{MAX_FRAME_BYTES}",
                        )
                        return
                    if len(buf) < idx + 4 + n:
                        break
                    body = buf[idx + 4 : idx + 4 + n]
                    try:
                        msg = json.loads(body.decode("utf-8"))
                        if not isinstance(msg, dict):
                            raise ValueError("frame body is not a JSON object")
                    except (UnicodeDecodeError, ValueError) as e:
                        self._fatal(buf, f"frame body is not a JSON object: {e}")
                        return
                    self.frames.append(body)
                    buf = buf[idx + 4 + n :]
        except OSError as e:
            self.err = e
        self.leftover = buf


def wait_frame(reader: Reader, pred, timeout=30, label="frame"):
    deadline = time.time() + timeout
    i = 0
    while time.time() < deadline:
        if reader.parse_errors:
            raise SmokeFailure(
                f"{label}: stdout frame parse error: {reader.parse_errors[0]}"
            )
        if reader.err is not None:
            raise SmokeFailure(f"{label}: stdout read error: {reader.err}")
        while i < len(reader.frames):
            msg = json.loads(reader.frames[i])
            i += 1
            if pred(msg):
                return msg
        time.sleep(0.05)
    dump = []
    for f in reader.frames:
        try:
            dump.append(json.loads(f))
        except ValueError:
            dump.append(f"<unparseable {len(f)} bytes>")
    raise SmokeFailure(
        f"timeout waiting for {label}, got {len(reader.frames)} frames, "
        f"err={reader.err}, parse_errors={reader.parse_errors}, "
        f"frames={short(dump, 1500)}"
    )


def send(proc, body):
    try:
        proc.stdin.write(frame(body))
        proc.stdin.flush()
    except (BrokenPipeError, OSError, ValueError) as e:
        raise SmokeFailure(f"writing to plugin stdin failed: {e}") from e


def expect_result(msg, label):
    if "error" in msg or "result" not in msg:
        raise SmokeFailure(f"{label} expected result, got: {short(msg)}")
    result = msg["result"]
    if not isinstance(result, dict):
        raise SmokeFailure(f"{label} result is not an object: {short(msg)}")
    return result


def command_params(operation_id, command_id, inputs):
    return {
        "context": {
            "sessionID": SID,
            "generation": GEN,
            "operationID": operation_id,
            "remainingBudgetMs": 60000,
        },
        "commandID": command_id,
        "input": inputs,
        "streams": [],
    }


def stderr_tail(path, lines=30):
    try:
        with open(path, "rb") as fh:
            data = fh.read().decode(errors="replace").splitlines()
        return "\n".join(data[-lines:])
    except OSError as e:
        return f"<cannot read stderr log: {e}>"


def main():
    if len(sys.argv) > 2:
        print("usage: rpc_smoke.py [binary-path]", file=sys.stderr)
        return 2
    bin_path = Path(BIN)
    if not bin_path.is_file():
        print(f"FAIL: binary not found: {BIN}", file=sys.stderr)
        return 1
    print(f"binary: {BIN}", flush=True)

    data_root = tempfile.mkdtemp(prefix="markreview-smoke-data-")
    errlog = tempfile.NamedTemporaryFile(
        mode="wb", prefix="markreview-rpc-smoke-stderr-", suffix=".log",
        delete=False,
    )
    print(f"stderr log: {errlog.name}", flush=True)
    env = dict(os.environ)
    env["MACTOOL_PLUGIN_DATA_ROOT"] = data_root

    proc = None
    reader = None
    failure = None
    try:
        proc = subprocess.Popen(
            [BIN], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=errlog, env=env,
        )
        reader = Reader(proc.stdout.fileno())
        reader.start()

        # 1. initialize（模板序列：plugin.initialize）
        send(proc, {"jsonrpc": "2.0", "id": "h-1", "method": "plugin.initialize",
                    "params": {
                        "pluginID": PLUGIN_ID, "sessionID": SID,
                        "protocolVersions": [1], "hostAPI": "1.0.0",
                        "requiredFeatures": ["typedCommands"],
                        "limits": {"maxFrameBytes": 1048576,
                                   "maxChunkBytes": 262144,
                                   "maxResourceReadsInFlight": 4,
                                   "maxRequestsInFlight": 8}}})
        init = wait_frame(reader, lambda m: m.get("id") == "h-1",
                          timeout=30, label="initialize response")
        result = expect_result(init, "initialize")
        check(result.get("pluginID") == PLUGIN_ID,
              "initialize pluginID", short(result.get("pluginID")))
        check(result.get("protocolVersion") == 1,
              "initialize protocolVersion == 1",
              short(result.get("protocolVersion")))
        check("typedCommands" in (result.get("features") or []),
              "initialize negotiates typedCommands", short(result.get("features")))

        # 2. activate（模板序列：plugin.activate）
        send(proc, {"jsonrpc": "2.0", "id": "h-2", "method": "plugin.activate",
                    "params": {"sessionID": SID, "generation": GEN,
                               "grantedCapabilities": []}})
        act = wait_frame(reader, lambda m: m.get("id") == "h-2",
                         timeout=30, label="activate response")
        result = expect_result(act, "activate")
        check(result.get("generation") == GEN,
              "activate generation", short(result.get("generation")))
        check(set(result.get("commandIDs") or []) == EXPECTED_COMMANDS,
              "activate commandIDs == catalog",
              short(result.get("commandIDs")))
        check(result.get("providerIDs") == [],
              "activate providerIDs == []", short(result.get("providerIDs")))

        # 3. status 命令：真实现，断言 running/windows/pending
        send(proc, {"jsonrpc": "2.0", "id": "h-3", "method": "command.execute",
                    "params": command_params(
                        "op-status", PLUGIN_ID + ".status", {})})
        cmd = wait_frame(reader, lambda m: m.get("id") == "h-3",
                         timeout=30, label="status response")
        result = expect_result(cmd, "status")
        check(result.get("operationID") == "op-status",
              "status operationID", short(result.get("operationID")))
        output = result.get("output")
        if not isinstance(output, dict):
            raise SmokeFailure(f"status output is not an object: {short(result)}")
        check(output.get("running") is True,
              "status running == true", short(output.get("running")))
        check(isinstance(output.get("windows"), list),
              "status windows is a list", short(output.get("windows")))
        check(output.get("windows") == [],
              "status windows == [] (currently empty)",
              short(output.get("windows")))
        pending = output.get("pending")
        check(pending == 0 and not isinstance(pending, bool),
              "status pending == 0", short(pending))

        # 4. open 命令：真实建窗，返回 {label, opened}（label 形如 review-N）
        send(proc, {"jsonrpc": "2.0", "id": "h-4", "method": "command.execute",
                    "params": command_params(
                        "op-open", PLUGIN_ID + ".open", {"content": "# hi"})})
        cmd = wait_frame(reader, lambda m: m.get("id") == "h-4",
                         timeout=30, label="open response")
        result = expect_result(cmd, "open")
        output = result.get("output")
        if not isinstance(output, dict):
            raise SmokeFailure(f"open output is not an object: {short(result)}")
        check(output.get("opened") is True,
              "open opened == true", short(output.get("opened")))
        label = output.get("label") or ""
        check(isinstance(label, str) and label.startswith("review-"),
              "open label is review-*", short(label))

        # 5. deactivate（协议第 8.1 节：sessionID/generation/reason）
        send(proc, {"jsonrpc": "2.0", "id": "h-5", "method": "plugin.deactivate",
                    "params": {"sessionID": SID, "generation": GEN,
                               "reason": "shutdown"}})
        deact = wait_frame(reader, lambda m: m.get("id") == "h-5",
                           timeout=30, label="deactivate response")
        result = expect_result(deact, "deactivate")
        check(result.get("generation") == GEN,
              "deactivate generation", short(result.get("generation")))
        check(result.get("released") is True,
              "deactivate released == true", short(result.get("released")))
        check(result.get("residuals") == [],
              "deactivate residuals == []", short(result.get("residuals")))

        # 6. 关 stdin，进程须在超时内以 0 退出
        try:
            proc.stdin.close()
        except (BrokenPipeError, OSError) as e:
            raise SmokeFailure(f"closing stdin failed: {e}") from e
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired as e:
            raise SmokeFailure(
                "process did not exit within 15s after stdin close") from e
        check(proc.returncode == 0, "process exits with code 0",
              f"exit code: {proc.returncode}")

        # 7. stdout 每字节须被消费为合法帧（无杂讯、无半帧残留）
        reader.join(timeout=5)
        check(not reader.is_alive(), "stdout reader finished")
        check(reader.err is None, "stdout reader no read error",
              short(str(reader.err)) if reader.err else "")
        check(reader.parse_errors == [], "stdout frames all valid",
              short(reader.parse_errors))
        check(reader.leftover == b"", "stdout fully consumed (no stray bytes)",
              f"leftover={reader.leftover[:120]!r}")
        print(f"stdout: {reader.total_bytes} bytes, "
              f"{len(reader.frames)} frames, all valid", flush=True)
    except SmokeFailure as e:
        failure = e
    except (BrokenPipeError, OSError) as e:
        failure = SmokeFailure(f"io error: {e}")
    finally:
        if proc is not None and proc.poll() is None:
            try:
                if proc.stdin and not proc.stdin.closed:
                    proc.stdin.close()
            except (BrokenPipeError, OSError, ValueError):
                pass
            try:
                proc.terminate()
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)
            except OSError:
                pass
        if reader is not None:
            reader.join(timeout=5)
        errlog.close()

    if failure is not None:
        print(f"FAIL: {failure}", file=sys.stderr, flush=True)
        tail = stderr_tail(errlog.name)
        if tail:
            print(f"--- stderr tail ({errlog.name}) ---\n{tail}",
                  file=sys.stderr, flush=True)
        return 1
    print("SMOKE: PASS", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
