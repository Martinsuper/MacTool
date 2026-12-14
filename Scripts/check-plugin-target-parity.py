#!/usr/bin/env python3
"""校验原生插件 Target 同构性（project.yml）。

四个原生功能插件与测试宿主在 project.yml 中是复制块结构，仅
bundle id、MacToolFeatureID、目标名应不同；其余（编译设置、依赖、
源文件、entitlements 形态）必须一致，插件 MARKETING_VERSION 必须
同步。任一漂移即失败，提示同步修改全部复制块。
运行：python3 Scripts/check-plugin-target-parity.py
退出码：0 一致；1 不一致（打印首个差异行）。
未登记在 TARGETS 的 *Plugin 目标（process 插件形态天然不同构）只打印
WARN 提醒检查面缺口，不判失败——新增插件目标时应同时评估是否加入注册表。
"""
import re
import sys

PROJECT_YML = "project.yml"

TARGETS = {
    "MacToolClipboardPlugin": ("com.mactool.feature.clipboard", "clipboard"),
    "MacToolScreenshotPlugin": ("com.mactool.feature.screenshot", "screenshot"),
    "MacToolLauncherPlugin": ("com.mactool.feature.launcher", "launcher"),
    "MacToolInputPlugin": ("com.mactool.feature.scroll", "scroll"),
    "MacToolNativeFeatureTestHost": ("com.mactool.native-test-host", "test-harness"),
}
PLUGIN_TARGETS = [t for t in TARGETS if t != "MacToolNativeFeatureTestHost"]


def extract_blocks(text):
    lines = text.splitlines()
    start = next(i for i, l in enumerate(lines) if l.rstrip() == "targets:")
    blocks = {}
    current = None
    buf = []
    for line in lines[start + 1:]:
        if line.startswith("schemes:"):
            break
        m = re.match(r"^  ([A-Za-z0-9_]+):\s*$", line)
        if m:
            if current:
                blocks[current] = buf
            current = m.group(1)
            buf = []
        elif current:
            buf.append(line)
    if current:
        blocks[current] = buf
    return blocks


def normalize(block_lines, target):
    bundle_id, feature_id = TARGETS[target]
    text = "\n".join(block_lines)
    text = text.replace(target, "<TARGET>")
    text = text.replace(bundle_id, "<BUNDLE_ID>")
    text = text.replace(feature_id, "<FEATURE_ID>")
    # 各插件链接各自的同源运行时库（NativeFeature<Feature>Runtime），归一为同一占位。
    text = re.sub(r"NativeFeature(?:Clipboard|Screenshot|Launcher|Scroll)?Runtime", "<RUNTIME>", text)
    # 版本行单独比对后从结构块中剔除；编译条件行（各插件自己的
    # MACTOOL_FEATURE_*）与截图资源行（仅截图插件与测试宿主打入）同理。
    text = "\n".join(
        l for l in text.splitlines()
        if "MARKETING_VERSION:" not in l
        and "CURRENT_PROJECT_VERSION:" not in l
        and "SWIFT_ACTIVE_COMPILATION_CONDITIONS:" not in l
        and "Features/Screenshot/Resources" not in l
        and "buildPhase: resources" not in l
    )
    return text


def target_version(block_lines):
    for line in block_lines:
        m = re.search(r"MARKETING_VERSION:\s*(\S+)", line)
        if m:
            return m.group(1)
    return None


def main():
    with open(PROJECT_YML, encoding="utf-8") as fh:
        blocks = extract_blocks(fh.read())

    missing = [t for t in TARGETS if t not in blocks]
    if missing:
        print(f"FAIL: project.yml 缺少目标块: {missing}")
        return 1

    versions = {t: target_version(blocks[t]) for t in PLUGIN_TARGETS}
    if len(set(versions.values())) != 1:
        print(f"FAIL: 插件 MARKETING_VERSION 未同步: {versions}")
        return 1

    reference_name = PLUGIN_TARGETS[0]
    reference = normalize(blocks[reference_name], reference_name)
    for target in TARGETS:
        if target == reference_name:
            continue
        normalized = normalize(blocks[target], target)
        if normalized != reference:
            ref_lines = reference.splitlines()
            got_lines = normalized.splitlines()
            print(f"FAIL: {target} 与 {reference_name} 结构不一致")
            for i, (a, b) in enumerate(zip(ref_lines, got_lines)):
                if a != b:
                    print(f"  首差异行 {i + 1}:")
                    print(f"    {reference_name}: {a.strip()}")
                    print(f"    {target}: {b.strip()}")
                    break
            else:
                print(f"  行数不同: {len(ref_lines)} vs {len(got_lines)}")
            return 1

    unregistered = sorted(
        name for name in blocks
        if name.endswith("Plugin") and name not in TARGETS and name != "MacToolPluginTool"
    )
    if unregistered:
        print(
            f"WARN: 以下插件目标未登记在 parity 注册表"
            f"（结构漂移不会被本检查发现）: {unregistered}",
            file=sys.stderr,
        )

    print(f"PASS: {len(TARGETS)} 个插件目标结构一致，插件版本同步为 {versions[reference_name]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
