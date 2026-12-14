import assert from "node:assert/strict";
import test from "node:test";

import { ui } from "../dist/index.mjs";

test("ui.list 生成严格符合 InteractiveListView 的 JSON", () => {
  const view = ui.list({
    id: "main",
    navigationTitle: "示例",
    searchPlaceholder: "搜索",
    throttleSearchMs: 300,
    sections: [
      ui.section("s1", [
        ui.item({
          id: "a",
          title: "条目 A",
          subtitle: "副标题",
          accessories: [{ text: "标签" }],
          actions: [ui.action.callback("run-a", "运行")],
        }),
        ui.item("b", "条目 B"),
      ], "第一组"),
    ],
  });
  assert.deepEqual(view, {
    kind: "list",
    id: "main",
    navigationTitle: "示例",
    searchPlaceholder: "搜索",
    throttleSearchMs: 300,
    sections: [
      {
        id: "s1",
        title: "第一组",
        items: [
          {
            id: "a",
            title: "条目 A",
            subtitle: "副标题",
            accessories: [{ text: "标签" }],
            actions: [{ id: "run-a", title: "运行", kind: "runCallback" }],
          },
          { id: "b", title: "条目 B" },
        ],
      },
    ],
  });
  // Swift jsonRepresentation 的省略语义：false/未设置均不出现。
  assert.equal("isLoading" in view, false);
  assert.equal("accessories" in view.sections[0].items[1], false);
  assert.equal("actions" in view.sections[0].items[1], false);
});

test("ui.list 位置参数重载与 isLoading=true", () => {
  const view = ui.list("main", [ui.section("s", [])], { isLoading: true });
  assert.deepEqual(view, {
    kind: "list",
    id: "main",
    isLoading: true,
    sections: [{ id: "s", items: [] }],
  });
});

test("ui.detail 生成 InteractiveDetailView JSON（省略空数组）", () => {
  assert.deepEqual(ui.detail({ id: "d1", markdown: "# 标题" }), {
    kind: "detail",
    id: "d1",
    markdown: "# 标题",
  });
  assert.deepEqual(
    ui.detail("d2", "正文", {
      navigationTitle: "详情",
      metadata: [ui.metadata("来源", "示例"), { label: "状态", value: "ok", color: "green" }],
      actions: [ui.action.openURL("open", "打开", "https://example.com")],
    }),
    {
      kind: "detail",
      id: "d2",
      navigationTitle: "详情",
      markdown: "正文",
      metadata: [
        { label: "来源", value: "示例" },
        { label: "状态", value: "ok", color: "green" },
      ],
      actions: [
        { id: "open", title: "打开", kind: "openURL", payload: { url: "https://example.com" } },
      ],
    },
  );
});

test("ui.form 生成 InteractiveFormView JSON（required=false 省略）", () => {
  const view = ui.form({
    id: "f1",
    navigationTitle: "表单",
    submitTitle: "提交",
    fields: [
      ui.field.text("name", "名称", { placeholder: "请输入", required: true, value: "初始" }),
      ui.field.password("secret", "密码"),
      ui.field.toggle("enabled", "启用", { value: true }),
      ui.field.dropdown("level", "级别", [["低", "low"], { label: "高", value: "high" }]),
      { id: "note", kind: "textArea", title: "备注", value: "文本" },
    ],
  });
  assert.deepEqual(view, {
    kind: "form",
    id: "f1",
    navigationTitle: "表单",
    submitTitle: "提交",
    fields: [
      { id: "name", kind: "text", title: "名称", placeholder: "请输入", value: "初始", required: true },
      { id: "secret", kind: "password", title: "密码" },
      { id: "enabled", kind: "toggle", title: "启用", value: true },
      {
        id: "level",
        kind: "dropdown",
        title: "级别",
        options: [
          { label: "低", value: "low" },
          { label: "高", value: "high" },
        ],
      },
      { id: "note", kind: "textArea", title: "备注", value: "文本" },
    ],
  });
});

test("ui.action.* 的 kind 与 payload 约定", () => {
  assert.deepEqual(ui.action.copy("c1", "复制", "文本"), {
    id: "c1", title: "复制", kind: "copy", payload: { text: "文本" },
  });
  assert.deepEqual(ui.action.copy("c2", "复制", { text: "T", shortcut: "cmd+c" }), {
    id: "c2", title: "复制", kind: "copy", shortcut: "cmd+c", payload: { text: "T" },
  });
  assert.deepEqual(ui.action.paste("p1", "粘贴"), {
    id: "p1", title: "粘贴", kind: "paste",
  });
  assert.deepEqual(ui.action.openURL("o1", "打开", "https://example.com"), {
    id: "o1", title: "打开", kind: "openURL", payload: { url: "https://example.com" },
  });
  // DSL 名称 callback -> 线缆 kind runCallback
  assert.deepEqual(ui.action.callback("cb", "回调", { payload: { x: 1 } }), {
    id: "cb", title: "回调", kind: "runCallback", payload: { x: 1 },
  });
  assert.deepEqual(ui.action.runCallback("cb2", "回调2"), {
    id: "cb2", title: "回调2", kind: "runCallback",
  });
  assert.deepEqual(ui.action.submit("s1", "提交", { style: "default" }), {
    id: "s1", title: "提交", kind: "submit", style: "default",
  });
  assert.throws(() => ui.action.make({ id: "x", title: "X", kind: "nope" }), /kind 非法/);
});

test("手写字面量经构造器归一化后省略 undefined/null 与空数组", () => {
  const view = ui.list({
    id: "main",
    searchText: undefined,
    sections: [
      {
        id: "s1",
        items: [
          { id: "i1", title: "条目", accessories: [], actions: [], subtitle: null },
        ],
      },
    ],
  });
  assert.deepEqual(view, {
    kind: "list",
    id: "main",
    sections: [{ id: "s1", items: [{ id: "i1", title: "条目" }] }],
  });
  assert.equal(JSON.stringify(view).includes("undefined"), false);
});
