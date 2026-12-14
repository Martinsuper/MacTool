import {
  CodeBlockLanguageSelector,
  EmojiSelector,
  FootnoteTool,
  ImageResizeBar,
  ImageToolBar,
  InlineFormatToolbar,
  LinkTools,
  Muya,
  ParagraphFrontButton,
  ParagraphFrontMenu,
  ParagraphQuickInsertMenu,
  PreviewToolBar,
  TableColumnToolbar,
  TableDragBar,
  TableRowColumMenu,
  en,
  zh,
} from '@muyajs/core'
import { getCurrentWindow, invoke, listen, openDialog as open, saveDialog as save } from './bridge'
import '@muyajs/core/lib/core.css'
import './style.css'
import { closeDiagramZoom, setupDiagramZoom } from './diagram-zoom'

interface DocumentPayload {
  content: string
  file_path: string | null
  title: string | null
  request_id: string | null
}

Muya.use(EmojiSelector)
Muya.use(FootnoteTool)
Muya.use(InlineFormatToolbar)
Muya.use(ImageToolBar)
Muya.use(ImageResizeBar)
Muya.use(CodeBlockLanguageSelector)
Muya.use(LinkTools, {
  jumpClick: (linkInfo: { href?: string } | null) => {
    const href = linkInfo?.href
    if (href && /^https?:\/\//.test(href)) {
      window.open(href, '_blank', 'noopener,noreferrer')
    }
  },
})
Muya.use(ParagraphFrontButton)
Muya.use(ParagraphFrontMenu)
Muya.use(ParagraphQuickInsertMenu)
Muya.use(TableColumnToolbar)
Muya.use(TableDragBar)
Muya.use(TableRowColumMenu)
Muya.use(PreviewToolBar)

const isTauri = (window as any).__MR_NATIVE__ === true

// 控制台错误回传宿主 stderr（Swift 侧以 MARKREVIEW_DEBUG_CONSOLE 门控），便于定位渲染异常。
if (isTauri) {
  window.addEventListener('error', (event: ErrorEvent) => {
    try {
      const stack = event.error instanceof Error ? event.error.stack : undefined
      void invoke('console_error', { message: `${event.message} @ ${event.filename}:${event.lineno}\n${stack ?? ''}` })
    } catch {
      // 回传失败不影响页面运行
    }
  })
  window.addEventListener('unhandledrejection', (event: PromiseRejectionEvent) => {
    try {
      const reason = event.reason
      const detail = reason instanceof Error ? `${reason.message}\n${reason.stack ?? ''}` : String(reason)
      void invoke('console_error', { message: `unhandledrejection: ${detail}` })
    } catch {
      // 回传失败不影响页面运行
    }
  })
}

const docTitleEl = document.querySelector('#doc-title') as HTMLElement
const docDirtyEl = document.querySelector('#doc-dirty') as HTMLElement
const reviewBadgeEl = document.querySelector('#review-badge') as HTMLElement
const reviewBadgeTextEl = document.querySelector('#review-badge-text') as HTMLElement
const reviewControlsEl = document.querySelector('#review-dock') as HTMLElement
const reviewDockTitleEl = document.querySelector('#review-dock-title') as HTMLElement
const reviewCommentEl = document.querySelector('#review-comment') as HTMLTextAreaElement
const reviewHintEl = document.querySelector('#review-hint') as HTMLElement
const reviewHintTextEl = document.querySelector('#review-hint-text') as HTMLElement
const reviewToastEl = document.querySelector('#review-toast') as HTMLElement
const reviewToastTextEl = document.querySelector('#review-toast-text') as HTMLElement
const btnApprove = document.querySelector('#btn-approve') as HTMLButtonElement
const btnReject = document.querySelector('#btn-reject') as HTMLButtonElement
const btnOpen = document.querySelector('#btn-open') as HTMLButtonElement
const btnSave = document.querySelector('#btn-save') as HTMLButtonElement
const btnFullscreen = document.querySelector('#btn-fullscreen') as HTMLButtonElement
const btnPin = document.querySelector('#btn-pin') as HTMLButtonElement
const pinPopoverEl = document.querySelector('#pin-popover') as HTMLElement
const pinSlotGridEl = document.querySelector('#pin-slot-grid') as HTMLElement
const btnUnpin = document.querySelector('#btn-unpin') as HTMLButtonElement
const pinSlotChipEl = document.querySelector('#pin-slot-chip') as HTMLElement
// 评审列表总览窗已拆到独立入口 inbox.html / src/inbox.ts（不加载编辑器）

let overLimitToastShown = false

interface PinMeta {
  request_id: string | null
  pinned: boolean
  slot: string | null
  expanded: boolean
  degraded: boolean
  created_at?: number
  over_limit?: boolean
}

interface SlotOccupancy {
  slot: string
  label: string
  title: string | null
}

const SLOT_LABELS: Record<string, string> = {
  'top-left': '左上',
  'top-center': '顶部居中',
  'top-right': '右上',
  'middle-left': '左中',
  'middle-right': '右中',
  'bottom-left': '左下',
  'bottom-center': '底部居中',
  'bottom-right': '右下',
}

// 3x3 屏幕示意格（中间为当前窗口占位）
const SLOT_GRID: (string | null)[] = [
  'top-left', 'top-center', 'top-right',
  'middle-left', null, 'middle-right',
  'bottom-left', 'bottom-center', 'bottom-right',
]

let pinMeta: PinMeta = { request_id: null, pinned: false, slot: null, expanded: false, degraded: false }

let currentFilePath: string | null = null
let currentRequestId: string | null = null
let isDirty = false
let suppressDirtyOnce = false

type ReviewTone = 'reviewing' | 'busy' | 'success' | 'changes' | 'error'

let isSubmittingReview = false
let isWaitingForAgent = false
let documentVersion = 0
let reviewNotice: { text: string; tone: ReviewTone } | null = null
let reviewNoticeTimer: number | undefined
let reviewToastTimer: number | undefined
let reviewHintError: string | null = null

const UNTITLED_NAME = '未命名.md'

const container = document.querySelector('#editor') as HTMLElement
const prefersDarkTheme =
  typeof window.matchMedia === 'function' &&
  window.matchMedia('(prefers-color-scheme: dark)').matches
const muya = new Muya(container, {
  markdown: '# 你好，Mark Review\n',
  // 先以 en 构造再切 zh：zh 词条不全时 i18n 回退会读 resources.en，
  // 未注册 en 会直接抛错中断 setContent（如图片块文案缺键）。
  locale: en,
  frontMatter: true,
  footnote: true,
  superSubScript: true,
  math: true,
  isGitlabCompatibilityEnabled: true,
  codeBlockLineNumbers: true,
  mermaidTheme: prefersDarkTheme ? 'dark' : 'default',
})
muya.locale(zh)
muya.init()
// 图表（Mermaid / PlantUML 等）右上角放大查看。
// 注意：Muya 会在初始化时用新节点替换传入的容器，因此这里使用 muya.domNode。
setupDiagramZoom(muya.domNode)
// 暴露实例便于自动化测试与调试
;(window as any).__muya = muya

let lastAutosizedComment = ''
function autosizeComment() {
  const value = reviewCommentEl.value
  // 值未变且已量过高度时跳过强制回流（外部清空时会同时清掉 inline 高度，自然失效）
  if (value === lastAutosizedComment && reviewCommentEl.style.height) {
    updateReviewHint()
    return
  }
  lastAutosizedComment = value
  reviewCommentEl.style.height = 'auto'
  reviewCommentEl.style.height = `${Math.min(reviewCommentEl.scrollHeight, 140)}px`
  reviewHintError = null
  updateReviewHint()
}

function hasReviewComment() {
  return reviewCommentEl.value.trim().length > 0
}

function setReviewHint(text: string, tone: 'approve' | 'changes' | 'busy' | 'error') {
  if (reviewHintTextEl.textContent !== text) reviewHintTextEl.textContent = text
  if (reviewHintEl.dataset.tone !== tone) reviewHintEl.dataset.tone = tone
}

function updateReviewHint() {
  if (isSubmittingReview) {
    setReviewHint('正在提交审阅结果，请稍候…', 'busy')
    return
  }
  if (isWaitingForAgent) {
    setReviewHint('批注已回传，等待 AI 返回修改结果…', 'busy')
    return
  }
  if (reviewHintError) {
    setReviewHint(reviewHintError, 'error')
    return
  }
  const willRequestChanges = hasReviewComment()
  setReviewHint(
    willRequestChanges
      ? '提交 · 结果：提出修改（已填写批注）'
      : '提交 · 结果：确认通过（批注为空）',
    willRequestChanges ? 'changes' : 'approve',
  )
}

function renderReviewStatus() {
  let tone: ReviewTone = 'reviewing'
  let text = '待你审阅'
  let visible = Boolean(currentRequestId)

  if (isSubmittingReview) {
    tone = 'busy'
    text = '正在提交…'
    visible = true
  } else if (isWaitingForAgent) {
    tone = 'busy'
    text = '等待 AI 返回修改结果…'
    visible = true
  } else if (reviewNotice) {
    tone = reviewNotice.tone
    text = reviewNotice.text
    visible = true
  }

  reviewBadgeEl.hidden = !visible
  reviewBadgeEl.dataset.tone = tone
  reviewBadgeTextEl.textContent = text
}

function flashReviewStatus(text: string, tone: ReviewTone, duration = 6000) {
  reviewNotice = { text, tone }
  window.clearTimeout(reviewNoticeTimer)
  reviewNoticeTimer = window.setTimeout(() => {
    reviewNotice = null
    renderReviewStatus()
  }, duration)
  renderReviewStatus()
}

function clearReviewStatus() {
  window.clearTimeout(reviewNoticeTimer)
  reviewNotice = null
  renderReviewStatus()
}

function showReviewToast(text: string, tone: ReviewTone, duration = 5000) {
  reviewToastTextEl.textContent = text
  reviewToastEl.dataset.tone = tone
  reviewToastEl.hidden = false
  reviewToastEl.classList.remove('mr-toast-enter')
  void reviewToastEl.offsetWidth
  reviewToastEl.classList.add('mr-toast-enter')
  window.clearTimeout(reviewToastTimer)
  reviewToastTimer = window.setTimeout(() => {
    reviewToastEl.hidden = true
  }, duration)
}

function updateReviewDisabled() {
  const busy = isSubmittingReview || isWaitingForAgent
  btnApprove.disabled = busy
  btnReject.disabled = busy
  reviewCommentEl.disabled = busy
}

function updateToolbarUI() {
  docDirtyEl.hidden = !isDirty
  const inReview = Boolean(currentRequestId) || isWaitingForAgent
  reviewControlsEl.hidden = !inReview
  document.body.classList.toggle('review-mode', inReview)
  if (inReview) {
    reviewDockTitleEl.textContent = currentFilePath
      ? `AI 审阅请求 · ${currentFilePath.split(/[/\\]/).pop()}`
      : 'AI 审阅请求'
    reviewControlsEl.classList.remove('mr-review-dock-enter')
    void reviewControlsEl.offsetWidth
    reviewControlsEl.classList.add('mr-review-dock-enter')
    measureDockSpace()
  } else {
    reviewCommentEl.value = ''
    reviewCommentEl.style.height = ''
  }
  updateReviewDisabled()
  updateReviewHint()
  renderReviewStatus()
}

function measureDockSpace() {
  if (reviewControlsEl.hidden) return
  const height = reviewControlsEl.offsetHeight
  if (height > 0) {
    document.documentElement.style.setProperty('--mr-dock-space', `${height + 24}px`)
  }
}

if (typeof ResizeObserver === 'function') {
  new ResizeObserver(measureDockSpace).observe(reviewControlsEl)
}

function loadDocument(doc: DocumentPayload) {
  documentVersion += 1
  isSubmittingReview = false
  isWaitingForAgent = false
  reviewCommentEl.value = ''
  reviewCommentEl.style.height = ''
  window.clearTimeout(reviewToastTimer)
  reviewToastEl.hidden = true
  currentFilePath = doc.file_path ?? null
  currentRequestId = doc.request_id ?? null
  isDirty = false
  suppressDirtyOnce = true
  reviewHintError = null
  clearReviewStatus()

  const displayTitle =
    doc.title ||
    (doc.file_path ? doc.file_path.split(/[/\\]/).pop() : null) ||
    UNTITLED_NAME
  docTitleEl.textContent = displayTitle
  docTitleEl.title = doc.file_path ?? displayTitle
  document.title = `${displayTitle} - Mark Review`

  closeDiagramZoom()
  muya.setContent(doc.content, false)
  updateToolbarUI()
}

muya.on('json-change', () => {
  if (suppressDirtyOnce) {
    suppressDirtyOnce = false
    return
  }
  if (!isDirty) {
    isDirty = true
    updateToolbarUI()
  }
})

async function handleOpenFile() {
  if (!isTauri) return
  try {
    const picked = await open({
      multiple: false,
      directory: false,
      filters: [{ name: 'Markdown 文件', extensions: ['md', 'markdown', 'mdx', 'txt'] }],
    })
    if (typeof picked !== 'string') return
    const doc = await invoke<DocumentPayload>('open_file_from_path', { path: picked })
    loadDocument(doc)
  } catch (error) {
    showReviewToast(`打开文件失败：${error instanceof Error ? error.message : String(error)}`, 'error', 6000)
  }
}

function updateFullscreenButton(fullscreen: boolean) {
  btnFullscreen.classList.toggle('is-fullscreen', fullscreen)
  btnFullscreen.classList.toggle('is-active', fullscreen)
  btnFullscreen.setAttribute('aria-pressed', String(fullscreen))
}

async function handleToggleFullscreen() {
  if (isTauri) {
    const next = await invoke<boolean>('toggle_fullscreen')
    updateFullscreenButton(next)
    return
  }
  if (!document.fullscreenElement) {
    await document.documentElement.requestFullscreen()
    updateFullscreenButton(true)
  } else {
    await document.exitFullscreen()
    updateFullscreenButton(false)
  }
}

function updatePinUI() {
  btnPin.classList.toggle('is-pinned', pinMeta.pinned)
  btnPin.title = pinMeta.pinned ? `已钉在${SLOT_LABELS[pinMeta.slot ?? ''] ?? ''}，点击更改槽位 (⌘⇧P)` : '钉住到边角槽位 (⌘⇧P)'
  btnUnpin.hidden = !pinMeta.pinned
  if (pinMeta.pinned && pinMeta.slot) {
    pinSlotChipEl.hidden = false
    pinSlotChipEl.textContent = `${SLOT_LABELS[pinMeta.slot] ?? pinMeta.slot}${pinMeta.expanded ? ' · 展开中' : ''}`
  } else {
    pinSlotChipEl.hidden = true
  }
}

async function refreshPinUI() {
  if (!isTauri) return
  try {
    pinMeta = await invoke<PinMeta>('get_pin_state')
    updatePinUI()
    if (pinMeta.over_limit && !overLimitToastShown) {
      overLimitToastShown = true
      showReviewToast('同时打开的评审窗口已达 6 个，新窗口为普通浮窗，仍可正常评审', 'busy', 6000)
    }
  } catch {
    // 非 Tauri 预览环境忽略
  }
}

function setPinPopoverOpen(open: boolean) {
  pinPopoverEl.hidden = !open
  btnPin.setAttribute('aria-expanded', String(open))
}

async function renderSlotGrid() {
  pinSlotGridEl.innerHTML = ''
  let occupancy: SlotOccupancy[] = []
  if (isTauri) {
    try {
      occupancy = await invoke<SlotOccupancy[]>('get_slot_occupancy')
    } catch {
      occupancy = []
    }
  }
  const occupiedBy = new Map(occupancy.map((o) => [o.slot, o.title || '已被占用']))
  for (const slotId of SLOT_GRID) {
    if (slotId === null) {
      const cell = document.createElement('div')
      cell.className = 'mr-slot is-center'
      cell.textContent = '当前窗口'
      pinSlotGridEl.appendChild(cell)
      continue
    }
    const btn = document.createElement('button')
    btn.type = 'button'
    const isCurrent = pinMeta.pinned && pinMeta.slot === slotId
    const occupant = occupiedBy.get(slotId)
    const occupiedByOther = Boolean(occupant) && !isCurrent
    btn.className = `mr-slot${isCurrent ? ' is-current' : ''}`
    btn.disabled = occupiedByOther
    const name = document.createElement('span')
    name.textContent = SLOT_LABELS[slotId] ?? slotId
    const sub = document.createElement('small')
    sub.textContent = isCurrent ? '当前槽位' : occupiedByOther ? occupant! : '空闲'
    btn.append(name, sub)
    btn.addEventListener('click', async () => {
      if (!isTauri) return
      try {
        pinMeta = await invoke<PinMeta>('set_pin', { slot: slotId })
        updatePinUI()
        setPinPopoverOpen(false)
      } catch (error) {
        showReviewToast(`钉住失败：${String(error)}`, 'error', 6000)
      }
    })
    pinSlotGridEl.appendChild(btn)
  }
}

async function handlePinNext() {
  if (!isTauri) return
  try {
    pinMeta = await invoke<PinMeta>('pin_next')
    updatePinUI()
    if (!pinPopoverEl.hidden) await renderSlotGrid()
  } catch (error) {
    showReviewToast(`钉住失败：${String(error)}`, 'error', 6000)
  }
}

async function handleToggleExpanded() {
  if (!isTauri) return
  try {
    pinMeta = await invoke<PinMeta>('set_expanded', { expanded: !pinMeta.expanded })
    updatePinUI()
  } catch (error) {
    showReviewToast(`展开/收起失败：${String(error)}`, 'error', 6000)
  }
}

async function handleSaveFile() {
  if (!isTauri) return
  try {
    await saveFileToPath()
  } catch (error) {
    showReviewToast(`保存失败：${error instanceof Error ? error.message : String(error)}`, 'error', 6000)
  }
}

async function saveFileToPath() {
  let targetPath = currentFilePath
  if (!targetPath) {
    const picked = await save({
      defaultPath: docTitleEl.textContent || UNTITLED_NAME,
      filters: [{ name: 'Markdown 文件', extensions: ['md', 'markdown'] }],
    })
    if (!picked) return
    targetPath = picked
  }
  await invoke('save_file_to_path', {
    path: targetPath,
    content: muya.getMarkdown(),
  })
  currentFilePath = targetPath
  const name = targetPath.split(/[/\\]/).pop() || UNTITLED_NAME
  docTitleEl.textContent = name
  docTitleEl.title = targetPath
  isDirty = false
  updateToolbarUI()
}

async function handleReviewSubmit(status: 'approved' | 'changes_requested') {
  if (!isTauri || !currentRequestId || isSubmittingReview) return
  const requestId = currentRequestId
  const submittedVersion = documentVersion
  const comment = reviewCommentEl.value.trim() || null
  const hadFilePath = Boolean(currentFilePath)

  reviewHintError = null
  isSubmittingReview = true
  updateReviewDisabled()
  updateReviewHint()
  renderReviewStatus()

  try {
    await invoke('submit_review', {
      requestId,
      status,
      content: muya.getMarkdown(),
      comment,
      filePath: currentFilePath,
    })

    // A new document may arrive before the submit command's acknowledgement.
    if (documentVersion !== submittedVersion) return
    currentRequestId = null
    if (status === 'approved') {
      isDirty = false
    }
    isSubmittingReview = false
    isWaitingForAgent = status === 'changes_requested'

    if (status === 'approved') {
      flashReviewStatus(hadFilePath ? '已通过 · 改动已保存' : '已通过 · 结果已回传', 'success')
      showReviewToast(
        hadFilePath ? '已确认通过，修改已保存到原文件' : '已确认通过，审阅结果已回传 Agent',
        'success',
      )
    } else {
      clearReviewStatus()
      showReviewToast('批注与最新内容已回传，正在等待 AI 修改', 'changes')
    }
    updateToolbarUI()
  } catch (error) {
    if (documentVersion !== submittedVersion) return
    isSubmittingReview = false
    updateReviewDisabled()
    const message = error instanceof Error ? error.message : String(error)
    reviewHintError = `提交失败：${message}`
    flashReviewStatus('提交失败 · 可重试', 'error', 8000)
    updateReviewHint()
    renderReviewStatus()
  }
}

btnOpen.addEventListener('click', () => {
  void handleOpenFile()
})

btnSave.addEventListener('click', () => {
  void handleSaveFile()
})

btnFullscreen.addEventListener('click', () => {
  void handleToggleFullscreen()
})

btnPin.addEventListener('click', async (e) => {
  e.stopPropagation()
  if (pinPopoverEl.hidden) {
    await renderSlotGrid()
    setPinPopoverOpen(true)
  } else {
    setPinPopoverOpen(false)
  }
})

pinPopoverEl.addEventListener('click', (e) => {
  e.stopPropagation()
})

window.addEventListener('click', () => {
  setPinPopoverOpen(false)
})

btnUnpin.addEventListener('click', async () => {
  if (!isTauri) return
  try {
    pinMeta = await invoke<PinMeta>('set_pin', { slot: null })
    updatePinUI()
    await renderSlotGrid()
  } catch (error) {
    showReviewToast(`取消钉住失败：${String(error)}`, 'error', 6000)
  }
})

// 双击工具栏空白区：展开/收起已钉窗口
document.querySelector('.mr-toolbar')?.addEventListener('dblclick', (e) => {
  if (!(e.target as HTMLElement).closest('button')) {
    void handleToggleExpanded()
  }
})

btnApprove.addEventListener('click', () => {
  void handleReviewSubmit('approved')
})

btnReject.addEventListener('click', () => {
  void handleReviewSubmit('changes_requested')
})

reviewCommentEl.addEventListener('input', autosizeComment)

reviewCommentEl.addEventListener('keydown', (e) => {
  if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
    e.preventDefault()
    // 批注为空视为确认通过；填写了批注则按「提出修改」提交
    void handleReviewSubmit(hasReviewComment() ? 'changes_requested' : 'approved')
  }
})

window.addEventListener('keydown', (e) => {
  if (e.key === 'Escape' && !pinPopoverEl.hidden) {
    setPinPopoverOpen(false)
    btnPin.focus()
    return
  }
  const mod = e.metaKey || e.ctrlKey
  if (mod && e.shiftKey && e.key.toLowerCase() === 'p') {
    e.preventDefault()
    void handlePinNext()
  } else if (mod && e.shiftKey && e.key.toLowerCase() === 'e') {
    e.preventDefault()
    void handleToggleExpanded()
  } else if (mod && e.key.toLowerCase() === 's') {
    e.preventDefault()
    void handleSaveFile()
  } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'o') {
    e.preventDefault()
    void handleOpenFile()
  }
})

if (isTauri) {
  // 多窗口：每个窗口只加载属于自己的文档（把当前窗口 label 传给 Rust 路由）
  void invoke<DocumentPayload | null>('get_document_for_window', {
    label: typeof getCurrentWindow === 'function' ? getCurrentWindow().label : 'main',
  }).then((doc) => {
    if (doc) {
      loadDocument(doc)
    }
  })

  void invoke<boolean>('is_fullscreen').then((fullscreen) => {
    updateFullscreenButton(fullscreen)
  })

  void refreshPinUI()
  // 拖拽吸附等后端触发的钉位变化后及时刷新按钮/标签状态
  window.addEventListener('focus', () => void refreshPinUI())
  const pollPinState = () => {
    window.setTimeout(() => {
      if (!document.hidden) void refreshPinUI()
      pollPinState()
    }, 3000)
  }
  pollPinState()

  // 定向投递到本窗口的文档更新（Rust emit_to label）；初始化时由 get_document_for_window 兜底
  void listen<DocumentPayload>('open-document', (event) => {
    loadDocument(event.payload)
  })
}
