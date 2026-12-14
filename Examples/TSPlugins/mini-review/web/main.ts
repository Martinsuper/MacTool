// Mini Review 托管 WebView 前端（经 @mactool/sdk/web 使用宿主桥）。
//
// - 宿主内：`invoke("list-items")` 拉取条目并渲染；订阅后端推送的
//   `items:updated` 事件热更新列表；每条「审批」按钮调 `invoke("decide")`；
//   工具栏按钮分别调 `pin` / `unpin` / `expand` / `close`；
// - 普通浏览器：桥调用抛出 MacToolWebBridgeUnavailableError，页面显示
//   降级提示并渲染静态示例条目（不调用任何宿主能力）。

import {
  MacToolWebBridgeUnavailableError,
  expand,
  invoke,
  isMacToolHosted,
  mactool,
  on,
  pin,
  unpin,
} from "@mactool/sdk/web";

interface ReviewItem {
  id: string;
  title: string;
  detail?: string;
  status: string;
}

interface ListItemsResult {
  items: ReviewItem[];
}

interface DecideResult {
  id: string;
  approved: boolean;
  status: string;
}

const FALLBACK_ITEMS: ReviewItem[] = [
  { id: "fallback-1", title: "（浏览器降级模式示例条目）", status: "pending" },
];

function el<T extends HTMLElement>(selector: string): T {
  const node = document.querySelector<T>(selector);
  if (!node) throw new Error(`页面缺少元素：${selector}`);
  return node;
}

function setStatus(text: string): void {
  el<HTMLParagraphElement>("#status").textContent = text;
}

function renderItems(items: ReviewItem[], onDecide: (id: string) => void): void {
  const list = el<HTMLUListElement>("#items");
  list.replaceChildren(
    ...items.map((item) => {
      const li = document.createElement("li");
      li.dataset.id = item.id;
      const label = document.createElement("span");
      label.textContent = item.title;
      const status = document.createElement("span");
      status.className = "item-status";
      status.textContent = `[${item.status}]`;
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = "审批";
      button.style.marginLeft = "8px";
      button.addEventListener("click", () => onDecide(item.id));
      li.append(label, status, button);
      return li;
    }),
  );
}

function isReviewItemArray(value: unknown): value is ReviewItem[] {
  return (
    Array.isArray(value) &&
    value.every(
      (entry) =>
        entry !== null &&
        typeof entry === "object" &&
        typeof (entry as ReviewItem).id === "string" &&
        typeof (entry as ReviewItem).title === "string",
    )
  );
}

async function main(): Promise<void> {
  const app = el<HTMLDivElement>("#app");

  const guard = async (action: () => Promise<unknown>): Promise<void> => {
    try {
      await action();
    } catch (error) {
      if (error instanceof MacToolWebBridgeUnavailableError) {
        setStatus("当前不在 MacTool 托管 WebView 中，窗口控制与审批不可用（浏览器降级模式）。");
      } else {
        setStatus(`操作失败：${error instanceof Error ? error.message : String(error)}`);
      }
    }
  };

  const refresh = async (): Promise<void> => {
    const result = await invoke<ListItemsResult>("list-items", {});
    renderItems(result.items, (id) => {
      void guard(async () => {
        const decided = await invoke<DecideResult>("decide", { id });
        setStatus(
          decided.approved ? `已批准条目 ${decided.id}` : `已拒绝条目 ${decided.id}`,
        );
        await refresh();
      });
    });
  };

  el<HTMLButtonElement>("#btn-pin").addEventListener("click", () => {
    void guard(async () => {
      await pin("top-right");
      setStatus("已钉位到右上角。");
    });
  });
  el<HTMLButtonElement>("#btn-unpin").addEventListener("click", () => {
    void guard(async () => {
      await unpin();
      setStatus("已取消钉位。");
    });
  });
  el<HTMLButtonElement>("#btn-expand").addEventListener("click", () => {
    void guard(async () => {
      await expand();
      setStatus("已展开窗口。");
    });
  });
  el<HTMLButtonElement>("#btn-close").addEventListener("click", () => {
    void guard(() => mactool.close());
  });

  if (!isMacToolHosted()) {
    app.dataset.hostStatus = "browser";
    setStatus(
      "浏览器降级模式：未检测到 window.mactool，以下为静态示例条目。" +
        "请在 MacTool 审查面板中打开以获得完整功能。",
    );
    renderItems(FALLBACK_ITEMS, () => undefined);
    return;
  }

  app.dataset.hostStatus = "mactool";
  const off = on("items:updated", (payload) => {
    const items = (payload as ListItemsResult | undefined)?.items;
    if (isReviewItemArray(items)) {
      renderItems(items, (id) => {
        void guard(async () => {
          await invoke<DecideResult>("decide", { id });
          await refresh();
        });
      });
    }
  });
  window.addEventListener("pagehide", () => off(), { once: true });

  try {
    await refresh();
    setStatus("已通过宿主桥同步待审条目。");
  } catch (error) {
    setStatus(`获取待审条目失败：${error instanceof Error ? error.message : String(error)}`);
    renderItems(FALLBACK_ITEMS, () => undefined);
  }
}

void main();
