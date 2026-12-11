#!/usr/bin/env python3
"""Feature 文件编译守卫的施加/校验。

每个原生插件 Target 通过 SWIFT_ACTIVE_COMPILATION_CONDITIONS 定义
MACTOOL_FEATURE_<NAME>（测试宿主为 MACTOOL_UI_TEST_HOST），因此
Features/<X>/** 下每个 Swift 文件的全部内容必须被
`#if MACTOOL_FEATURE_<X> || MACTOOL_UI_TEST_HOST` 包裹——未包裹的
文件会被每个插件无差别编译，正是历史上四插件全量打包的根因。

用法：
  python3 Scripts/feature-file-guards.py --apply   # 为缺守卫文件补守卫
  python3 Scripts/feature-file-guards.py --check   # CI 校验，缺失即失败
"""
import sys
from pathlib import Path

ROOT = Path("Plugins/NativeFeatures/Runtime/Features")
FEATURES = {
    "Clipboard": "MACTOOL_FEATURE_CLIPBOARD",
    "Screenshot": "MACTOOL_FEATURE_SCREENSHOT",
    "Launcher": "MACTOOL_FEATURE_LAUNCHER",
    "Scroll": "MACTOOL_FEATURE_SCROLL",
}


def guard_for(feature_dir: str) -> str:
    return FEATURES[feature_dir]


def main() -> int:
    mode = sys.argv[1] if len(sys.argv) > 1 else "--check"
    if mode not in ("--apply", "--check"):
        print(__doc__)
        return 2

    problems = []
    for feature_dir, condition in FEATURES.items():
        header = f"#if {condition} || MACTOOL_UI_TEST_HOST\n"
        for path in sorted((ROOT / feature_dir).rglob("*.swift")):
            text = path.read_text(encoding="utf-8")
            if text.startswith(header) and text.rstrip().endswith("#endif"):
                continue
            if mode == "--check":
                problems.append(str(path))
            else:
                wrapped = header + text.rstrip("\n") + "\n\n#endif\n"
                path.write_text(wrapped, encoding="utf-8")
                print(f"guarded: {path}")

    if problems:
        print("FAIL: 以下 Feature 文件缺少编译守卫（--apply 可修复）:")
        for path in problems:
            print(f"  {path}")
        return 1
    if mode == "--check":
        print("PASS: 全部 Feature 文件均有编译守卫")
    return 0


if __name__ == "__main__":
    sys.exit(main())
