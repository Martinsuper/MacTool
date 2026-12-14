/**
 * 图表放大查看。
 *
 * Muya 渲染 Mermaid / PlantUML / Vega-Lite 图表时，会把结果输出到
 * `figure.mu-diagram-block > div.mu-diagram-preview` 中。复杂图表在正文宽度内
 * 往往难以看清，这里为每个渲染完成的图表注入一个右上角放大按钮，点击后
 * 打开全屏灯箱，支持滚轮缩放、拖拽平移、适应窗口与 1:1 查看。
 *
 * 图表每次重新渲染都会替换 preview 的 innerHTML，因此使用 MutationObserver
 * 监听并自动补回按钮。
 */

const ZOOM_BTN_CLASS = 'mr-diagram-zoom-btn'
const ZOOMABLE_CLASS = 'mr-zoomable'

const MIN_SCALE = 0.05
const MAX_SCALE = 8
const FIT_MARGIN = 80

const ZOOM_BTN_ICON = `
<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
  <polyline points="15 3 21 3 21 9" />
  <polyline points="9 21 3 21 3 15" />
  <line x1="21" y1="3" x2="14" y2="10" />
  <line x1="3" y1="21" x2="10" y2="14" />
</svg>`

const FIT_ICON = `
<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
  <polyline points="8 3 3 3 3 8" />
  <polyline points="16 3 21 3 21 8" />
  <polyline points="16 21 21 21 21 16" />
  <polyline points="8 21 3 21 3 16" />
</svg>`

const CLOSE_ICON = `
<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
  <line x1="18" y1="6" x2="6" y2="18" />
  <line x1="6" y1="6" x2="18" y2="18" />
</svg>`

interface Size {
  width: number
  height: number
}

interface ViewState extends Size {
  scale: number
  tx: number
  ty: number
}

interface DragState {
  pointerId: number
  startX: number
  startY: number
  originTx: number
  originTy: number
  moved: boolean
}

interface ZoomBinding {
  rendered: Element
  button: HTMLButtonElement
  observer: ResizeObserver
}

/** preview 节点会随渲染结果保留，因此用 WeakMap 记录其放大按钮绑定 */
const bindings = new WeakMap<HTMLElement, ZoomBinding>()
/** 已绑定 preview 的强引用集合，仅用于周期性清理已被编辑器移除的节点（防 ResizeObserver 泄漏） */
const boundPreviews = new Set<HTMLElement>()

let overlayEl: HTMLDivElement | null = null
let stageEl: HTMLDivElement | null = null
let canvasEl: HTMLDivElement | null = null
let levelEl: HTMLSpanElement | null = null
let isOpen = false
let dragState: DragState | null = null
let lastTrigger: HTMLElement | null = null

const view: ViewState = { width: 0, height: 0, scale: 1, tx: 0, ty: 0 }

function clamp(value: number, min: number, max: number) {
  return Math.min(Math.max(value, min), max)
}

/** 找到 preview 中真正由图表库渲染出的 svg / img（排除我们注入的按钮图标） */
function findRendered(preview: Element): Element | null {
  const candidates = Array.from(preview.querySelectorAll('svg, img'))
  return candidates.find((el) => !el.closest(`.${ZOOM_BTN_CLASS}`)) ?? null
}

function measureElement(el: Element): Size {
  if (el instanceof SVGElement) {
    const svg = el as SVGSVGElement
    const box = svg.viewBox?.baseVal
    if (box && box.width > 0 && box.height > 0) {
      return { width: box.width, height: box.height }
    }
    const rect = svg.getBoundingClientRect()
    const width = rect.width || Number(svg.getAttribute('width')) || 0
    const height = rect.height || Number(svg.getAttribute('height')) || 0
    return { width: width || 800, height: height || 600 }
  }

  const img = el as HTMLImageElement
  if (img.naturalWidth > 0 && img.naturalHeight > 0) {
    return { width: img.naturalWidth, height: img.naturalHeight }
  }
  const rect = img.getBoundingClientRect()
  return { width: rect.width || 800, height: rect.height || 600 }
}

/** 让克隆出来的图表按自然尺寸渲染，后续缩放交给 canvas 的 transform */
function sizeClone(el: Element, size: Size) {
  el.setAttribute('width', String(size.width))
  el.setAttribute('height', String(size.height))
  if ('style' in el) {
    const style = (el as HTMLElement).style
    style.width = `${size.width}px`
    style.height = `${size.height}px`
    style.maxWidth = 'none'
    style.maxHeight = 'none'
    style.display = 'block'
  }
}

let appliedWidth = -1
let appliedHeight = -1
let appliedLevel = ''

function applyView() {
  if (!canvasEl) return
  // 宽高仅在尺寸变化时写入；缩放/拖拽期间只更新 transform 与百分比文本
  if (appliedWidth !== view.width) {
    canvasEl.style.width = `${view.width}px`
    appliedWidth = view.width
  }
  if (appliedHeight !== view.height) {
    canvasEl.style.height = `${view.height}px`
    appliedHeight = view.height
  }
  canvasEl.style.transform = `translate3d(${view.tx}px, ${view.ty}px, 0) scale(${view.scale})`
  if (levelEl) {
    const level = `${Math.round(view.scale * 100)}%`
    if (level !== appliedLevel) {
      levelEl.textContent = level
      appliedLevel = level
    }
  }
}

function clampTranslation() {
  if (!stageEl) return
  const rect = stageEl.getBoundingClientRect()
  const width = view.width * view.scale
  const height = view.height * view.scale
  if (width <= rect.width) {
    view.tx = (rect.width - width) / 2
  } else {
    view.tx = clamp(view.tx, rect.width - width, 0)
  }
  if (height <= rect.height) {
    view.ty = (rect.height - height) / 2
  } else {
    view.ty = clamp(view.ty, rect.height - height, 0)
  }
}

function fitToStage() {
  if (!stageEl) return
  const rect = stageEl.getBoundingClientRect()
  const availableWidth = Math.max(rect.width - FIT_MARGIN * 2, 40)
  const availableHeight = Math.max(rect.height - FIT_MARGIN * 2, 40)
  let scale = Math.min(availableWidth / view.width, availableHeight / view.height)
  if (!Number.isFinite(scale) || scale <= 0) scale = 1
  view.scale = clamp(scale, MIN_SCALE, MAX_SCALE)
  view.tx = (rect.width - view.width * view.scale) / 2
  view.ty = (rect.height - view.height * view.scale) / 2
  applyView()
}

function zoomAt(px: number, py: number, targetScale: number) {
  const next = clamp(targetScale, MIN_SCALE, MAX_SCALE)
  const ratio = next / view.scale
  view.tx = px - (px - view.tx) * ratio
  view.ty = py - (py - view.ty) * ratio
  view.scale = next
  clampTranslation()
  applyView()
}

function zoomAtCenter(targetScale: number) {
  if (!stageEl) return
  const rect = stageEl.getBoundingClientRect()
  zoomAt(rect.width / 2, rect.height / 2, targetScale)
}

function setSize(size: Size) {
  view.width = size.width
  view.height = size.height
}

function openDiagram(preview: Element) {
  const source = findRendered(preview)
  if (!source) return

  const overlay = ensureOverlay()
  if (!canvasEl) return

  dragState = null
  const clone = source.cloneNode(true) as Element
  const size = measureElement(source)
  setSize(size)
  sizeClone(clone, size)

  canvasEl.replaceChildren(clone)
  overlay.hidden = false
  isOpen = true
  document.body.classList.add('mr-zoom-open')
  overlay.classList.remove('mr-zoom-overlay-enter')
  void overlay.offsetWidth
  overlay.classList.add('mr-zoom-overlay-enter')
  applyView()
  fitToStage()
  overlay.focus({ preventScroll: true })

  // 若原始图片尚未加载完成，尺寸会在加载后修正
  if (clone instanceof HTMLImageElement && !clone.complete) {
    clone.addEventListener('load', () => {
      if (!isOpen) return
      const next = measureElement(clone)
      if (next.width === view.width && next.height === view.height) return
      setSize(next)
      sizeClone(clone, next)
      fitToStage()
    })
  }
}

export function closeDiagramZoom() {
  if (!overlayEl || !isOpen) return
  isOpen = false
  dragState = null
  overlayEl.hidden = true
  overlayEl.classList.remove('mr-zoom-overlay-enter')
  document.body.classList.remove('mr-zoom-open')
  if (canvasEl) canvasEl.replaceChildren()
  if (lastTrigger?.isConnected) lastTrigger.focus({ preventScroll: true })
  lastTrigger = null
}

function bindStageEvents(stage: HTMLDivElement) {
  stage.addEventListener('dragstart', (event) => event.preventDefault())

  stage.addEventListener('pointerdown', (event) => {
    if (event.button !== 0) return
    dragState = {
      pointerId: event.pointerId,
      startX: event.clientX,
      startY: event.clientY,
      originTx: view.tx,
      originTy: view.ty,
      moved: false,
    }
    stage.setPointerCapture(event.pointerId)
    stage.classList.add('is-dragging')
  })

  let dragFrame = 0
  stage.addEventListener('pointermove', (event) => {
    const drag = dragState
    if (!drag || drag.pointerId !== event.pointerId) return
    const dx = event.clientX - drag.startX
    const dy = event.clientY - drag.startY
    if (!drag.moved && Math.hypot(dx, dy) > 3) drag.moved = true
    if (!drag.moved) return
    view.tx = drag.originTx + dx
    view.ty = drag.originTy + dy
    if (!dragFrame) {
      dragFrame = requestAnimationFrame(() => {
        dragFrame = 0
        if (!dragState) return
        clampTranslation()
        applyView()
      })
    }
  })

  const endDrag = (event: PointerEvent) => {
    const drag = dragState
    if (!drag || drag.pointerId !== event.pointerId) return
    dragState = null
    stage.classList.remove('is-dragging')
    if (stage.hasPointerCapture(event.pointerId)) {
      stage.releasePointerCapture(event.pointerId)
    }
    // 点击空白区域（非图表本体）且未发生拖拽时关闭
    const target = event.target as Element | null
    if (!drag.moved && !target?.closest('.mr-zoom-canvas')) {
      closeDiagramZoom()
    }
  }

  stage.addEventListener('pointerup', endDrag)
  stage.addEventListener('pointercancel', endDrag)

  stage.addEventListener('dblclick', (event) => {
    event.preventDefault()
    if (Math.abs(view.scale - 1) < 0.01) {
      fitToStage()
    } else {
      zoomAtCenter(1)
    }
  })
}

function bindOverlayEvents(overlay: HTMLDivElement) {
  if (!stageEl) return

  let wheelFrame = 0
  let pendingWheel: { x: number; y: number; deltaY: number; deltaMode: number } | null = null
  overlay.addEventListener(
    'wheel',
    (event) => {
      if (!isOpen || !stageEl) return
      event.preventDefault()
      const rect = stageEl.getBoundingClientRect()
      if (pendingWheel) {
        pendingWheel.deltaY += event.deltaY
        pendingWheel.x = event.clientX - rect.left
        pendingWheel.y = event.clientY - rect.top
      } else {
        pendingWheel = {
          x: event.clientX - rect.left,
          y: event.clientY - rect.top,
          deltaY: event.deltaY,
          deltaMode: event.deltaMode,
        }
      }
      if (!wheelFrame) {
        wheelFrame = requestAnimationFrame(() => {
          wheelFrame = 0
          const pending = pendingWheel
          pendingWheel = null
          if (!pending || !isOpen) return
          const step = pending.deltaMode === 1 ? 0.05 : 0.0018
          const factor = Math.exp(-pending.deltaY * step)
          zoomAt(pending.x, pending.y, view.scale * factor)
        })
      }
    },
    { passive: false },
  )

  overlay.addEventListener('click', (event) => {
    const button = (event.target as Element | null)?.closest('[data-zoom-act]')
    if (!(button instanceof HTMLElement)) return
    event.preventDefault()
    const action = button.dataset.zoomAct
    if (action === 'in') zoomAtCenter(view.scale * 1.25)
    else if (action === 'out') zoomAtCenter(view.scale / 1.25)
    else if (action === 'fit') fitToStage()
    else if (action === 'actual') zoomAtCenter(1)
    else if (action === 'close') closeDiagramZoom()
  })

  window.addEventListener(
    'keydown',
    (event) => {
      if (!isOpen) return
      if (event.key === 'Escape') {
        event.preventDefault()
        event.stopPropagation()
        closeDiagramZoom()
      } else if (event.key === '+' || event.key === '=') {
        event.preventDefault()
        zoomAtCenter(view.scale * 1.25)
      } else if (event.key === '-' || event.key === '_') {
        event.preventDefault()
        zoomAtCenter(view.scale / 1.25)
      } else if (event.key === '0') {
        event.preventDefault()
        fitToStage()
      } else if (event.key === '1') {
        event.preventDefault()
        zoomAtCenter(1)
      }
    },
    // 捕获阶段处理，避免 Esc 等按键同时被编辑器（Muya）响应
    true,
  )

  window.addEventListener('resize', () => {
    if (!isOpen) return
    clampTranslation()
    applyView()
  })
}

function ensureOverlay(): HTMLDivElement {
  if (overlayEl) return overlayEl

  const overlay = document.createElement('div')
  overlay.className = 'mr-zoom-overlay'
  overlay.hidden = true
  overlay.tabIndex = -1
  overlay.setAttribute('role', 'dialog')
  overlay.setAttribute('aria-modal', 'true')
  overlay.setAttribute('aria-label', '图表放大查看')
  overlay.innerHTML = `
    <div class="mr-zoom-stage">
      <div class="mr-zoom-canvas"></div>
    </div>
    <div class="mr-zoom-toolbar" role="toolbar" aria-label="图表缩放">
      <button class="mr-zoom-act" type="button" data-zoom-act="out" title="缩小 (-)" aria-label="缩小">−</button>
      <span class="mr-zoom-level" aria-live="off">100%</span>
      <button class="mr-zoom-act" type="button" data-zoom-act="in" title="放大 (+)" aria-label="放大">+</button>
      <span class="mr-zoom-divider" aria-hidden="true"></span>
      <button class="mr-zoom-act" type="button" data-zoom-act="fit" title="适应窗口 (0)" aria-label="适应窗口">${FIT_ICON}</button>
      <button class="mr-zoom-act mr-zoom-act-text" type="button" data-zoom-act="actual" title="原始大小 (1)" aria-label="原始大小">1:1</button>
    </div>
    <button class="mr-zoom-close" type="button" data-zoom-act="close" title="关闭 (Esc)" aria-label="关闭">${CLOSE_ICON}</button>
    <div class="mr-zoom-hint">滚轮缩放 · 拖拽平移 · 双击切换 · Esc 关闭</div>
  `
  document.body.appendChild(overlay)

  overlayEl = overlay
  stageEl = overlay.querySelector('.mr-zoom-stage')
  canvasEl = overlay.querySelector('.mr-zoom-canvas')
  levelEl = overlay.querySelector('.mr-zoom-level')

  if (stageEl) bindStageEvents(stageEl)
  bindOverlayEvents(overlay)

  return overlay
}

/** 让按钮贴住图表本体的右上角：(图外侧优先，空间不足时回落到图内右上角) */
function placeButton(preview: HTMLElement, rendered: Element, button: HTMLButtonElement) {
  const previewRect = preview.getBoundingClientRect()
  const rect = rendered.getBoundingClientRect()
  if (!previewRect.width || !rect.width || !rect.height) return

  const gap = 8
  const width = button.offsetWidth || 26
  const top = Math.max(rect.top - previewRect.top + gap, 6)
  const roomRight = previewRect.right - rect.right
  const outside = roomRight >= width + gap * 2
  const left = outside
    ? rect.right - previewRect.left + gap
    : rect.right - previewRect.left - width - gap

  button.style.left = `${Math.round(left)}px`
  button.style.top = `${Math.round(top)}px`
  button.style.right = 'auto'
}

function unbindPreview(preview: HTMLElement) {
  const binding = bindings.get(preview)
  if (!binding) return
  binding.observer.disconnect()
  binding.button.remove()
  bindings.delete(preview)
  boundPreviews.delete(preview)
  preview.classList.remove(ZOOMABLE_CLASS)
}

/** 为编辑器内的图表预览挂载放大能力（含后续重新渲染的图表） */
export function setupDiagramZoom(container: HTMLElement) {
  const enhance = () => {
    // 清理已被编辑器移除的 preview 绑定，否则其 ResizeObserver 会随闭包常驻泄漏
    for (const preview of boundPreviews) {
      if (!preview.isConnected) unbindPreview(preview)
    }
    const previews = container.querySelectorAll<HTMLElement>(
      'figure.mu-diagram-block > div.mu-diagram-preview',
    )
    for (const preview of previews) {
      const rendered = findRendered(preview)
      const binding = bindings.get(preview)

      if (!rendered) {
        unbindPreview(preview)
        continue
      }
      if (binding && binding.rendered === rendered && binding.button.isConnected) {
        placeButton(preview, rendered, binding.button)
        continue
      }

      unbindPreview(preview)
      preview.classList.add(ZOOMABLE_CLASS)

      const button = document.createElement('button')
      button.type = 'button'
      button.className = ZOOM_BTN_CLASS
      button.title = '放大查看'
      button.setAttribute('aria-label', '放大查看图表')
      button.innerHTML = ZOOM_BTN_ICON
      preview.appendChild(button)
      placeButton(preview, rendered, button)

      // 图表尺寸随窗口或排版变化时，按钮跟随图表右上角
      const observer = new ResizeObserver(() => placeButton(preview, rendered, button))
      observer.observe(preview)
      observer.observe(rendered)
      bindings.set(preview, { rendered, button, observer })
      boundPreviews.add(preview)
    }
  }

  let scheduled = false
  const schedule = () => {
    if (scheduled) return
    scheduled = true
    requestAnimationFrame(() => {
      scheduled = false
      enhance()
    })
  }

  const isDiagramMutation = (mutations: MutationRecord[]) =>
    mutations.some((mutation) => {
      const target =
        mutation.target.nodeType === Node.ELEMENT_NODE
          ? (mutation.target as Element)
          : mutation.target.parentElement
      if (target?.closest('figure.mu-diagram-block')) return true
      return Array.from(mutation.addedNodes).some(
        (node) =>
          node instanceof Element &&
          (node.matches('figure.mu-diagram-block') ||
            node.querySelector('figure.mu-diagram-block') !== null),
      )
    })

  const observer = new MutationObserver((mutations) => {
    // 普通文本编辑不触发全量扫描；只有图表块自身变化时才重新增强
    if (isDiagramMutation(mutations)) schedule()
  })
  observer.observe(container, { childList: true, subtree: true })

  // 捕获阶段拦截，避免点击放大按钮时触发 Muya 图表块的「聚焦代码」逻辑
  container.addEventListener(
    'click',
    (event) => {
      const target = event.target as Element | null
      const button = target?.closest(`.${ZOOM_BTN_CLASS}`)
      if (!button) return
      event.preventDefault()
      event.stopPropagation()
      const preview = button.closest('div.mu-diagram-preview')
      if (!preview) return
      lastTrigger = button as HTMLElement
      openDiagram(preview)
    },
    true,
  )

  container.addEventListener(
    'mousedown',
    (event) => {
      const target = event.target as Element | null
      if (!target?.closest(`.${ZOOM_BTN_CLASS}`)) return
      event.preventDefault()
      event.stopPropagation()
    },
    true,
  )

  enhance()

  window.addEventListener('beforeunload', () => observer.disconnect())
}
