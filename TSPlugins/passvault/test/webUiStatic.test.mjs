// TS 密码库 Web UI 静态回归测试：绑定一致性与本次审计高危项的防回归断言。
// 直接读取 web/main.ts、web/index.html、web/style.css 源码做结构校验，
// 不需要 DOM 环境；每条断言对应一类真实发生过的 UI 故障。

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const webDir = path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "web");
const mainTs = readFileSync(path.join(webDir, "main.ts"), "utf8");
const indexHtml = readFileSync(path.join(webDir, "index.html"), "utf8");
const styleCss = readFileSync(path.join(webDir, "style.css"), "utf8");

test("字面 #id 选择器全部在 index.html 中存在（动态生成前缀除外）", () => {
  const htmlIds = new Set([...indexHtml.matchAll(/ id="([^"]+)"/g)].map((m) => m[1]));
  const dynamicPrefixes = ["rp-", "rs-", "re-", "tab-"];
  const literalIds = new Set(
    [...mainTs.matchAll(/#([A-Za-z][A-Za-z0-9_-]*)/g)].map((m) => m[1]),
  );
  const missing = [...literalIds].filter(
    (id) =>
      !htmlIds.has(id) &&
      !dynamicPrefixes.some((p) => id.startsWith(p)) &&
      !id.startsWith("000") &&
      id !== "fff" && // hex 颜色误报过滤（main.ts 理论上无颜色，但防回归误伤）
      id !== "setup" && // doMigrateLegacy 的 "#setup" 前缀基底（拼接 -include-sync 等）
      id !== "settings", // 同上 "#settings" 前缀基底
  );
  assert.deepEqual(missing, []);
});

test("锁定图标：locked:true 不得被 lastStatus 展开覆盖", () => {
  assert.ok(
    !mainTs.includes("{ needsSetup: false, locked: true, ...lastStatus }"),
    "lockVault 展开顺序回归：locked:true 被 ...lastStatus 覆盖",
  );
  assert.match(mainTs, /\{\s*\.\.\.lastStatus,\s*needsSetup:\s*false,\s*locked:\s*true\s*\}/);
});

test("applyStatus 失败关闭：空状态不得判为已解锁", () => {
  assert.ok(mainTs.includes("status.locked !== false"));
  assert.ok(mainTs.includes("const known ="));
});

test("条目选择防竞态：selectSeq 代次校验存在", () => {
  assert.ok(mainTs.includes("++selectSeq"));
  assert.ok(mainTs.includes("seq !== selectSeq"));
});

test("视图代次防回写：isCurrentView 复检存在", () => {
  assert.ok(mainTs.includes("function isCurrentView"));
  assert.ok(mainTs.includes("viewSeq += 1"));
});

test("确认后执行防重复：confirmAction 且执行期禁用按钮", () => {
  assert.ok(mainTs.includes("async function confirmAction"));
  const usedSites = mainTs.split("confirmAction(").length - 1;
  assert.ok(usedSites >= 6, `confirmAction 调用点过少：${usedSites}`);
});

test("锁定清理覆盖工作区全部输入，含中继凭据", () => {
  assert.ok(
    mainTs.includes("#workspace input, #workspace textarea, #workspace select"),
    "clearSensitiveDom 应统一清扫工作区输入",
  );
  assert.ok(mainTs.includes("closeRelayEditor()"));
});

test("页签白名单与 aria 同步存在", () => {
  assert.ok(mainTs.includes("VALID_TABS"));
  assert.ok(mainTs.includes('setAttribute("aria-selected"'));
  assert.ok(indexHtml.includes('role="tabpanel"'));
  assert.ok(indexHtml.includes("aria-controls"));
});

test("深色模式按钮悬停样式存在", () => {
  const darkBlock = styleCss.slice(styleCss.indexOf("@media (prefers-color-scheme: dark)"));
  assert.ok(darkBlock.includes("button:hover"), "深色下 button:hover 缺失会与深色文字同色");
});

test("条目键盘可达：renderItems 设置 tabIndex 与按键处理", () => {
  assert.ok(mainTs.includes("li.tabIndex = 0"));
  assert.ok(mainTs.includes('event.key === "Enter"'));
});
