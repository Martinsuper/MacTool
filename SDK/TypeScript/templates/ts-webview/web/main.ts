// MacTool 托管 WebView 前端模板（通过 @mactool/sdk/web 使用宿主桥）。
//
// - 宿主内：经 `mactool.invoke("query")` 调后端命令渲染列表；
// - 普通浏览器：桥调用抛出 MacToolWebBridgeUnavailableError，页面显示
//   降级提示并以静态示例数据渲染（不调用任何宿主能力）。

import {
  MacToolWebBridgeUnavailableError,
  createMacToolWebBridge,
} from "@mactool/sdk/web";

interface QueryResult {
  items: { id: string; title: string }[];
}

const FALLBACK_ITEMS: QueryResult["items"] = [
  { id: "fallback", title: "（浏览器降级模式示例数据）" },
];

function el<T extends HTMLElement>(selector: string): T {
  const node = document.querySelector<T>(selector);
  if (!node) throw new Error(`页面缺少元素：${selector}`);
  return node;
}

function renderItems(items: QueryResult["items"]): void {
  const list = el<HTMLUListElement>("#items");
  list.replaceChildren(
    ...items.map((item) => {
      const li = document.createElement("li");
      li.textContent = item.title;
      li.dataset.id = item.id;
      return li;
    }),
  );
}

async function main(): Promise<void> {
  const bridge = createMacToolWebBridge();
  const status = el<HTMLParagraphElement>("#status");
  const app = el<HTMLDivElement>("#app");

  const guard = async (action: () => Promise<unknown>): Promise<void> => {
    try {
      await action();
    } catch (error) {
      if (error instanceof MacToolWebBridgeUnavailableError) {
        status.textContent =
          "当前不在 MacTool 托管 WebView 中，窗口与对话框按钮不可用（浏览器降级模式）。";
      } else {
        status.textContent = `操作失败：${error instanceof Error ? error.message : String(error)}`;
      }
    }
  };

  el<HTMLButtonElement>("#btn-pin").addEventListener("click", () => {
    void guard(async () => {
      await bridge.pin("top-right");
      status.textContent = "已钉位到右上角。";
    });
  });
  el<HTMLButtonElement>("#btn-expand").addEventListener("click", () => {
    void guard(async () => {
      await bridge.expand();
      status.textContent = "已展开窗口。";
    });
  });
  el<HTMLButtonElement>("#btn-dialog").addEventListener("click", () => {
    void guard(async () => {
      const result = await bridge.openDialog({ title: "选择文件" });
      status.textContent = result.cancelled
        ? "已取消选择。"
        : `已选择：${result.paths.join("、")}`;
    });
  });
  el<HTMLButtonElement>("#btn-close").addEventListener("click", () => {
    void guard(() => bridge.close());
  });

  if (!bridge.isHosted) {
    app.dataset.hostStatus = "browser";
    status.textContent =
      "浏览器降级模式：未检测到 window.mactool，以下为静态示例数据。" +
      "请在 MacTool 插件的 WebView 面板中打开以获得完整功能。";
    renderItems(FALLBACK_ITEMS);
    return;
  }

  app.dataset.hostStatus = "mactool";
  const off = bridge.on("query:updated", (payload) => {
    const result = payload as QueryResult | undefined;
    if (Array.isArray(result?.items)) renderItems(result.items);
  });
  // 示例：页面卸载时退订（SPA 路由切换时同样适用）。
  window.addEventListener("pagehide", () => off(), { once: true });

  try {
    const result = await bridge.invoke<QueryResult>("query", {});
    renderItems(result.items);
    status.textContent = "已通过宿主桥获取后端数据。";
  } catch (error) {
    status.textContent = `调用后端命令失败：${
      error instanceof Error ? error.message : String(error)
    }`;
    renderItems(FALLBACK_ITEMS);
  }
}

void main();
