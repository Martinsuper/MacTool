import { fileURLToPath } from 'node:url'
import { defineConfig, type Plugin } from 'vite'

const MUYA_ES_DIR_RE = /[\\/]@muyajs[\\/]core[\\/]lib[\\/]es[\\/]/
const MUYA_MERMAID_IMPORT_RE = /^\.\.\/mermaid\.core-[^/]+\.mjs$/
const MUYA_PRISM_MIN_RE = /prism-[^/]+\.min-[^/]+\.mjs$/

/**
 * Muya 的 Prism 加载映射同时包含非 min 与 min 两份模块（glob 生成），
 * 但其加载器只按非 min 路径取用，min 版从不执行。把 min 动态导入打桩为空模块，
 * 可减少约 300 个无用 chunk（约 1.3 MB）而不影响任何语言高亮。
 */
function stubMuyaPrismMin(): Plugin {
  const stubId = '\0prism-min-stub'
  return {
    name: 'stub-muya-prism-min',
    enforce: 'pre',
    resolveId(source, importer) {
      if (importer && MUYA_ES_DIR_RE.test(importer) && MUYA_PRISM_MIN_RE.test(source)) {
        return stubId
      }
      return null
    },
    load(id) {
      if (id === stubId) return 'export default {}'
      return null
    },
  }
}

/**
 * @font-face 中 woff2 排在首位时，剥离其后的 woff/ttf 备选（WKWebView 恒选首个可用格式），
 * 避免打包三份格式。仅当 woff2 是第一个 url 时才裁剪，保证其余字体声明不受影响。
 */
function pruneFontFormats(): Plugin {
  return {
    name: 'prune-font-formats',
    enforce: 'pre',
    transform(code, id) {
      if (!id.split('?')[0].endsWith('.css') || !code.includes('@font-face')) return null
      const out = code.replace(/@font-face\{[^}]*\}/g, (block) => {
        const woff2Idx = block.indexOf('.woff2')
        if (woff2Idx === -1) return block
        const firstUrlIdx = block.indexOf('url(')
        if (firstUrlIdx === -1 || woff2Idx > block.indexOf('.woff)', firstUrlIdx)) return block
        if (woff2Idx > block.indexOf('.ttf', firstUrlIdx) && block.indexOf('.ttf', firstUrlIdx) !== -1)
          return block
        return block.replace(
          /(url\([^)]+\.woff2\)\s*format\("woff2"\))[^;}]*?(?=[;}])/,
          '$1',
        )
      })
      return out === code ? null : { code: out, map: null }
    },
  }
}

function fixMuyaMermaid(): Plugin {
  return {
    name: 'fix-muya-mermaid',
    enforce: 'pre',
    resolveId(source, importer) {
      if (importer && MUYA_ES_DIR_RE.test(importer) && MUYA_MERMAID_IMPORT_RE.test(source)) {
        return this.resolve('mermaid', importer, { skipSelf: true })
      }
      return null
    },
  }
}

export default defineConfig({
  base: './',
  plugins: [fixMuyaMermaid(), stubMuyaPrismMin(), pruneFontFormats()],
  build: {
    rollupOptions: {
      input: {
        main: fileURLToPath(new URL('./index.html', import.meta.url)),
        inbox: fileURLToPath(new URL('./inbox.html', import.meta.url)),
      },
    },
  },
  optimizeDeps: {
    esbuildOptions: {
      plugins: [
        {
          name: 'fix-muya-mermaid-esbuild',
          setup(build) {
            build.onResolve({ filter: MUYA_MERMAID_IMPORT_RE }, (args) => {
              if (MUYA_ES_DIR_RE.test(args.importer)) {
                return build.resolve('mermaid', {
                  resolveDir: args.resolveDir,
                  kind: args.kind,
                })
              }
              return null
            })
          },
        },
      ],
    },
  },
  server: {
    port: 5173,
    fs: {
      allow: ['.', '../marktext'],
    },
  },
})
