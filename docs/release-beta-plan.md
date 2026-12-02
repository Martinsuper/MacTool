# L2 · `v1.1.0-beta.1` 预发布流水线方案（PASI-127）

## 当前路径（2026-12-01）

项目负责人明确不配置 Developer ID 证书。后续版本使用 `v1.1.0-beta.2` 和默认的 `ad-hoc` 免证书发布路径，
无需 GitHub 发布密钥。产物名称标记 `ad-hoc`，Release 为草稿和 prerelease，附未公证说明与首次打开步骤。
`--production` / `signing_mode=developer-id` 仅保留为可选能力。旧标签不移动，旧失败 run 保留为历史证据。
本轮验证与交付见 [后续任务完成记录](followup-completion.md)。

## 历史状态（2026-11-29）

**代码准备已完成；经 Martin 确认已打并推送 `v1.1.0-beta.1`，首次发布 run 因
`production` 环境缺少签名/公证密钥而失败。** 配置密钥并重跑失败步骤后即可完成签名、公证与
Release 草稿；本文件同时保留发布方案与留档模板。

## 已完成的准备

| 项 | 改动 | 验证 |
| --- | --- | --- |
| 版本升到 1.1.0 预发布线 | `project.yml` 的 `MARKETING_VERSION` 由 `1.0.6` 改为 `1.1.0-beta.1` | `./Scripts/test-verify-release-version.sh` 9/9 通过 |
| 版本校验支持 semver 预发布段 | `Scripts/verify-release-version.sh` 接受 `1.1.0`、`1.1.0-beta.1`，拒绝两段版本号；tag 规范化后逐字匹配 | 预发布 tag 通过、正式 tag 仍通过、错配/非法 tag 被拒 |
| 构建步骤二次校验 | `.github/workflows/release.yml` 在比较 `GITHUB_REF_NAME` 与 bundle 版本前先做 semver 校验 | 静态检查；实际 run 待确认后执行 |
| 脚本回归 | 新增 `Scripts/test-verify-release-version.sh`，在临时 git 仓库中覆盖 9 个场景，不触碰真实 tag | 本地全绿 |
| 文档 | `README.md` 说明版本号支持预发布段 | — |

`CFBundleShortVersionString` 仍由 `$(MARKETING_VERSION)` 注入，DMG/ZIP 文件名沿用 bundle 版本，
因此发布产物会是 `MacTool-1.1.0-beta.1.dmg` / `.zip`。

## 本地验证结果（2026-11-29）

```
./Scripts/test-verify-release-version.sh
  9/9 PASS（预发布 tag 通过；正式 tag 仍通过；错配 / 非法 tag 被拒）
./Scripts/verify-release-version.sh
  版本校验通过：1.1.0-beta.1（未打 tag 时仅提示）
xcodegen generate + xcodebuild ... -only-testing:MacToolCoreTests test
  Executed 120 tests, 0 failures；构建产物 CFBundleShortVersionString = 1.1.0-beta.1
```

未执行：本地或远端打 tag、推送 tag、触发 `release.yml`、签名/公证与 Release 草稿。
这些都等 Martin 明确确认后按下方步骤执行。

## 首次执行结果（2026-11-29，Martin 确认后）

- 已打并推送 annotated tag `v1.1.0-beta.1`，指向 `b19d3bf`（PR #10 的 HEAD；PR 尚未合入 main，
  故本次 beta 从 PR HEAD 切出，check.yml 在该提交上为 success）。
- `release.yml` run：https://github.com/Martinsuper/MacTool/actions/runs/46223072653
  - ✓ Verify tag matches version（预发布 tag 被版本校验接受）
  - ✓ Build universal release（核心测试 + `arm64 x86_64` Release 构建通过）
  - ✗ Sign and notarize DMG and ZIP：`MACTOOL_CERTIFICATE_B64: parameter null or not set`
- 结论：代码侧流水线已打通；失败原因是 GitHub `production` environment 未配置 5 个发布密钥
  （`MACTOOL_CERTIFICATE_B64`、`MACTOOL_CERTIFICATE_PASSWORD`、`MACTOOL_NOTARY_KEY_B64`、
  `MACTOOL_NOTARY_KEY_ID`、`MACTOOL_NOTARY_ISSUER`；仓库与 environment secrets 列表均为空）。
  配置后在该 run 上点击 “Re-run failed jobs” 即可复用已通过的构建步骤。

## 待确认后的执行步骤

在确认「使用 `v1.1.0-beta.1` 作为预发布 tag」后，由发布负责人执行：

```bash
cd <MacTool 仓库>
git fetch origin --tags
git switch main && git pull --ff-only
# 先确认 HEAD 上已合入本方案且 CI check.yml 为绿
./Scripts/test-verify-release-version.sh          # 复核版本校验逻辑
git tag -a v1.1.0-beta.1 -m "MacTool 1.1.0 beta 1"
./Scripts/verify-release-version.sh --require-tag # 本地确认 tag/版本一致
git push origin v1.1.0-beta.1
```

`release.yml` 见 `v*` 推送后触发一次 run：`dist` 作业会跑核心测试、构建 `arm64 x86_64`
通用 Release、签名、公证，并创建 Release 草稿。需留档：

1. GitHub Actions run 链接（含成功状态）；
2. `MacTool-1.1.0-beta.1.dmg` / `.zip` / `*-SHA256SUMS.txt` 产物链接；
3. 签名与公证证据（`codesign -dv --verbose=4`、`spctl -a -vv`、`xcrun stapler validate`，
   或用 `Scripts/sign-release.sh` 的 runtime 校验输出）；
4. 干净账户下载安装与旧版覆盖升级的验证结论（见 `README.md` 发布前检查清单）。

若确认改为正式 tag，则把 `MARKETING_VERSION` 改为 `1.1.0`、使用 `v1.1.0`，
本方案的其余步骤与校验脚本无需改动（正式 tag 路径已有回归用例覆盖）。

## 回退

尚未 push 的 tag 可直接 `git tag -d v1.1.0-beta.1` 丢弃；已 push 且 run 失败时，
先删除远端 tag 终止后续动作，修复后重新打同名 tag 需显式 `--force` 并通知所有发布参与方。
不会自行合并主分支。
