import { defineConfig } from "vite";

// 前端源码位于 web/（index.html + main.ts），构建产物写入 dist/web，
// 与 manifest.execution.webviewRoot = "dist/web"、视图 entry = "index.html" 对齐。
// 注意 outDir 相对于 root（web/）解析，故此处写 "../dist/web"；
// base: './' 保证在 mactool-plugin://<pluginID>/ 虚拟域下相对路径可解析。
export default defineConfig({
  root: "web",
  base: "./",
  build: {
    outDir: "../dist/web",
    emptyOutDir: true,
  },
});
