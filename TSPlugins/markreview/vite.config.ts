import { resolve } from "node:path";

import { defineConfig } from "vite";

export default defineConfig({
  root: "web",
  base: "./",
  build: {
    outDir: "../dist/web",
    emptyOutDir: true,
    rollupOptions: {
      input: {
        index: resolve(__dirname, "web/index.html"),
        inbox: resolve(__dirname, "web/inbox.html"),
      },
    },
  },
});
