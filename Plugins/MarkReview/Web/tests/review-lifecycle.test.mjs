import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'
import vm from 'node:vm'
import ts from 'typescript'

// Ported from mark-review/tests/review-lifecycle.test.mjs.
//
// Execute the real frontend handlers with only the editor, DOM and native
// boundary mocked. The original mocked the Tauri modules
// (@tauri-apps/api/core invoke, @tauri-apps/api/event listen) and set
// window.__TAURI_INTERNALS__ so main.ts treated itself as native.
//
// The transplanted frontend imports invoke/listen/getCurrentWindow/
// openDialog/saveDialog from './bridge' instead, and treats itself as
// native when window.__MR_NATIVE__ === true. So this harness loads the
// real src/bridge.ts (transpiled the same way) in the same vm context
// and plays the Swift host on the other side of it:
//   page -> host : window.webkit.messageHandlers.bridge.postMessage({ id, cmd, args })
//   host -> page : window.__MR_resolve(id, value) / window.__MR_reject(id, message)
//   host -> page : window.__MR_emit(event, payload)   (event push, e.g. 'open-document')
// window.__MR_resolve/__MR_reject/__MR_emit are installed by bridge.ts
// itself when it is evaluated; window.__MR_NATIVE__/__MR_LABEL__ are the
// values the host would inject before page load.
const transpile = url =>
  ts.transpileModule(readFileSync(url, 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  }).outputText

const mainSource = transpile(new URL('../src/main.ts', import.meta.url))
const bridgeSource = transpile(new URL('../src/bridge.ts', import.meta.url))

async function setup() {
  const elements = new Map()
  const element = id => {
    if (!elements.has(id)) elements.set(id, {
      hidden: false, disabled: false, value: '', textContent: '', title: '',
      style: {}, dataset: {}, classList: { toggle() {}, add() {}, remove() {} },
      setAttribute() {},
      addEventListener() {},
    })
    return elements.get(id)
  }
  const timers = new Map()
  let timerId = 0
  let submissions = 0
  let pendingSubmitId = null
  class Muya {
    static use() {}
    domNode = {}
    init() {}
    on() {}
    setContent() {}
    getMarkdown() { return '# Edited' }
  }

  // Fake WKWebView host. postMessage is called synchronously by the real
  // bridge invoke(); resolving here settles that invoke's promise (its
  // continuation still runs as a microtask, as with a real host reply).
  function hostPostMessage(message) {
    const { id, cmd } = message ?? {}
    if (cmd === 'submit_review') { submissions++; pendingSubmitId = id; return }
    if (cmd === 'get_document_for_window') fakeWindow.__MR_resolve(id, null)
    else if (cmd === 'is_fullscreen') fakeWindow.__MR_resolve(id, false)
    else if (cmd === 'get_pin_state') fakeWindow.__MR_resolve(id, {
      request_id: null, pinned: false, slot: null, expanded: false, degraded: false,
    })
    else fakeWindow.__MR_resolve(id, null) // dialog_open / dialog_save / anything else
  }

  const fakeWindow = {
    __MR_NATIVE__: true,
    __MR_LABEL__: 'main',
    addEventListener() {},
    setTimeout(fn) { const id = ++timerId; timers.set(id, fn); return id },
    clearTimeout(id) { timers.delete(id) },
    webkit: { messageHandlers: { bridge: { postMessage: hostPostMessage } } },
  }

  // The real bridge module, evaluated once per setup in this vm context
  // (in a function wrapper so its exports land on bridgeModule.exports
  // instead of the context's main-module exports).
  const bridgeModule = { exports: {} }
  let bridgeLoaded = false
  function requireModule(name) {
    if (name === '@muyajs/core') return { Muya }
    if (name === './bridge') {
      if (!bridgeLoaded) {
        bridgeLoaded = true
        vm.runInContext(
          '(function (exports, module, require) {\n' + bridgeSource + '\n})(__bridgeExports, __bridgeModule, __testRequire)',
          context,
        )
      }
      return bridgeModule.exports
    }
    if (name === './diagram-zoom') return { setupDiagramZoom() {}, closeDiagramZoom() {} }
    return {}
  }

  const context = vm.createContext({
    exports: {},
    require: requireModule,
    __testRequire: requireModule,
    __bridgeExports: bridgeModule.exports,
    __bridgeModule: bridgeModule,
    window: fakeWindow,
    document: { querySelector: element, body: element('body') },
  })
  vm.runInContext(mainSource, context)
  // Flush the startup invokes issued at module load (get_document_for_window,
  // is_fullscreen, get_pin_state via refreshPinUI) before driving the test.
  await Promise.resolve()
  await Promise.resolve()
  const load = (requestId = 'r1') => fakeWindow.__MR_emit('open-document', {
    content: '# Document', file_path: null, title: 'Test', request_id: requestId,
  })
  load()
  return {
    element, load,
    resolveSubmit() {
      const id = pendingSubmitId; pendingSubmitId = null
      fakeWindow.__MR_resolve(id, undefined)
    },
    rejectSubmit(message) {
      const id = pendingSubmitId; pendingSubmitId = null
      fakeWindow.__MR_reject(id, message)
    },
    submit: status => vm.runInContext(`handleReviewSubmit('${status}')`, context),
    expireTimers() { for (const [id, callback] of [...timers]) { timers.delete(id); callback() } },
    get submissions() { return submissions },
  }
}

test('changes request stays busy after notification timers expire, until AI sends a document', async () => {
  const app = await setup()
  app.element('#review-comment').value = '请补充说明'
  const done = app.submit('changes_requested')
  assert.equal(app.element('#btn-reject').disabled, true)
  app.resolveSubmit()
  await done
  app.expireTimers()
  assert.equal(app.element('#review-badge').hidden, false)
  assert.equal(app.element('#review-badge').dataset.tone, 'busy')
  assert.match(app.element('#review-hint-text').textContent, /等待 AI/)
  assert.equal(app.element('#review-dock').hidden, false)
  assert.equal(app.element('#review-comment').value, '请补充说明')
  await app.submit('changes_requested')
  assert.equal(app.submissions, 1)
  app.load('r2')
  assert.equal(app.element('#btn-reject').disabled, false)
  assert.equal(app.element('#review-comment').value, '')
  assert.equal(app.element('#review-badge-text').textContent, '待你审阅')
})

for (const fails of [false, true]) {
  test(`new review arriving before old submission ${fails ? 'fails' : 'succeeds'} keeps its state`, async () => {
    const app = await setup()
    const done = app.submit('changes_requested')
    app.load('r2')
    if (fails) app.rejectSubmit('Old request failed')
    else app.resolveSubmit()
    await done
    assert.equal(app.element('#btn-reject').disabled, false)
    assert.equal(app.element('#review-badge-text').textContent, '待你审阅')
    assert.equal(app.element('#review-dock').hidden, false)
    assert.equal(app.element('#review-toast').hidden, true)
  })
}

test('submission failure leaves the current review available to retry', async () => {
  const app = await setup()
  const done = app.submit('changes_requested')
  app.rejectSubmit('offline')
  await done
  assert.equal(app.element('#btn-reject').disabled, false)
  assert.equal(app.element('#review-dock').hidden, false)
  assert.match(app.element('#review-hint-text').textContent, /提交失败.*offline/)
})

test('approval completes the review without waiting for a revision', async () => {
  const app = await setup()
  const done = app.submit('approved')
  app.resolveSubmit()
  await done
  app.expireTimers()
  assert.equal(app.element('#review-dock').hidden, true)
  assert.equal(app.element('#review-badge').hidden, true)
})

test('opening a different document clears the previous waiting state', async () => {
  const app = await setup()
  const done = app.submit('changes_requested')
  app.resolveSubmit()
  await done
  app.load(null)
  assert.equal(app.element('#review-dock').hidden, true)
  assert.equal(app.element('#review-badge').hidden, true)
  assert.equal(app.element('#btn-reject').disabled, false)
})
