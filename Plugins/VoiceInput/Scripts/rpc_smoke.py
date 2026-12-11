#!/usr/bin/env python3
"""假宿主冒烟：initialize -> activate -> command.execute(open) -> 关 stdin 退出。
验证点：activate 真启 AppState.start() 后（业务 print 经 freopen 落日志文件），
RPC 回执仍经备份 fd 正常返回且含 phase 字段。"""
import json, os, subprocess, sys, threading, time
from pathlib import Path

# 默认指向本仓库的构建产物；可用 argv[1] 覆盖为任意已打包的插件二进制路径。
ROOT = Path(__file__).resolve().parents[3]
BIN = sys.argv[1] if len(sys.argv) > 1 else str(
    ROOT / "dist/voiceinput-plugin/voiceinput.mactool-plugin"
    / "VoiceInputPlugin.app/Contents/MacOS/VoiceInputPlugin")
TMPROOT = "/private/var/folders/6b/ck561f0n0r7c757zggtrkdqm0000gn/T/opencode/smoke-root"

def frame(body: dict) -> bytes:
    payload = json.dumps(body, separators=(",", ":")).encode()
    return b"Content-Length: %d\r\n\r\n" % len(payload) + payload

class Reader(threading.Thread):
    def __init__(self, fd):
        super().__init__(daemon=True)
        self.fd = fd
        self.frames = []
        self.err = None
    def run(self):
        buf = b""
        try:
            while True:
                chunk = os.read(self.fd, 65536)
                if not chunk:
                    break
                buf += chunk
                while b"\r\n\r\n" in buf:
                    head, rest = buf.split(b"\r\n\r\n", 1)
                    n = None
                    for line in head.decode(errors="replace").split("\r\n"):
                        if line.lower().startswith("content-length:"):
                            n = int(line.split(":", 1)[1].strip())
                    if n is None or len(rest) < n:
                        break
                    self.frames.append(rest[:n])
                    buf = rest[n:]
        except OSError as e:
            self.err = e

def wait_frame(reader: Reader, pred, timeout=40):
    deadline = time.time() + timeout
    i = 0
    while time.time() < deadline:
        while i < len(reader.frames):
            msg = json.loads(reader.frames[i])
            i += 1
            if pred(msg):
                return msg
        time.sleep(0.1)
    dump = [json.loads(f) for f in reader.frames]
    raise TimeoutError(f"超时未收到帧, 已收 {len(reader.frames)} 帧, err={reader.err}, frames={json.dumps(dump, ensure_ascii=False)[:1500]}")

def main():
    os.makedirs(TMPROOT, exist_ok=True)
    env = dict(os.environ)
    env["MACTOOL_PLUGIN_DATA_ROOT"] = TMPROOT
    if os.environ.get("VOICE_SMOKE_TESTMODE") == "1":
        env["MACTOOL_PLUGIN_TEST_MODE"] = "1"
    else:
        env.pop("MACTOOL_PLUGIN_TEST_MODE", None)
    if os.environ.get("VOICE_SMOKE_NOROTATE") == "1":
        env["VOICE_NO_REDIRECT"] = "1"
    errlog = open("/private/var/folders/6b/ck561f0n0r7c757zggtrkdqm0000gn/T/opencode/smoke-stderr.log", "wb")
    proc = subprocess.Popen([BIN], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=errlog, env=env)
    reader = Reader(proc.stdout.fileno()); reader.start()
    sid = "smoke-session-1"; gen = "smoke-gen-1"

    proc.stdin.write(frame({"jsonrpc": "2.0", "id": "1", "method": "plugin.initialize", "params": {
        "pluginID": "com.folo.voiceinput", "sessionID": sid, "protocolVersions": [1],
        "hostAPI": "1.0.0", "requiredFeatures": ["typedCommands"],
        "limits": {"maxFrameBytes": 1048576, "maxChunkBytes": 262144,
                   "maxResourceReadsInFlight": 4, "maxRequestsInFlight": 8}}}))
    proc.stdin.flush()
    init = wait_frame(reader, lambda m: m.get("id") == "1")
    print("initialize ->", json.dumps(init.get("result") or init.get("error"), ensure_ascii=False)[:300])

    proc.stdin.write(frame({"jsonrpc": "2.0", "id": "2", "method": "plugin.activate", "params": {
        "sessionID": sid, "generation": gen, "grantedCapabilities": []}}))
    proc.stdin.flush()
    try:
        act = wait_frame(reader, lambda m: m.get("id") == "2", timeout=25)
        print("activate   ->", json.dumps(act.get("result") or act.get("error"), ensure_ascii=False)[:400])
    except TimeoutError as e:
        print("activate 超时（探 health.ping）:", e)
        proc.stdin.write(frame({"jsonrpc": "2.0", "id": "h1", "method": "health.ping", "params": {}}))
        proc.stdin.flush()
        try:
            hp = wait_frame(reader, lambda m: m.get("id") == "h1", timeout=10)
            print("health.ping ->", json.dumps(hp, ensure_ascii=False)[:200])
        except TimeoutError as e2:
            print("health.ping 超时:", e2)

    proc.stdin.write(frame({"jsonrpc": "2.0", "id": "3", "method": "command.execute", "params": {
        "context": {"sessionID": sid, "generation": gen, "operationID": "op-1",
                    "remainingBudgetMs": 60000},
        "commandID": "com.folo.voiceinput.open", "input": {}, "streams": []}}))
    proc.stdin.flush()
    cmd = wait_frame(reader, lambda m: m.get("id") == "3", timeout=40)
    print("command    ->", json.dumps(cmd.get("result") or cmd.get("error"), ensure_ascii=False)[:600])

    proc.stdin.write(frame({"jsonrpc": "2.0", "id": "4", "method": "command.execute", "params": {
        "context": {"sessionID": sid, "generation": gen, "operationID": "op-2",
                    "remainingBudgetMs": 60000},
        "commandID": "com.folo.voiceinput.settings", "input": {}, "streams": []}}))
    proc.stdin.flush()
    cmd2 = wait_frame(reader, lambda m: m.get("id") == "4", timeout=40)
    print("settings   ->", json.dumps(cmd2.get("result") or cmd2.get("error"), ensure_ascii=False)[:400])

    result = cmd.get("result") or {}
    output = result.get("output") or {}
    # 独立 App 在场时插件按决议拒启 BLE（conflict=true、无 phase）——这也是正确行为，判定 PASS；
    # 无冲突时要求 phase 回执。两种路径都要求 active=true。
    ok = output.get("active") is True and ("phase" in output or output.get("conflict") is True)
    print("PHASE:", output.get("phase"), "| CONFLICT:", output.get("conflict"),
          "| ACTIVE:", output.get("active"), "| SMOKE:", "PASS" if ok else "FAIL")

    proc.stdin.close()
    try:
        proc.wait(timeout=15)
    except subprocess.TimeoutExpired:
        proc.kill(); proc.wait(timeout=5)
    print("exit code:", proc.returncode)
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
