import { invoke } from './bridge'
import './style.css'

interface ReviewListItem {
  label: string
  title: string | null
  pinned: boolean
  slot: string | null
  degraded: boolean
  waiting_secs: number
  state: string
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

const reviewListEl = document.querySelector('#review-list') as HTMLElement
const reviewListEmptyEl = document.querySelector('#review-list-empty') as HTMLElement
const inboxCountEl = document.querySelector('#inbox-count') as HTMLElement

function formatWaiting(secs: number): string {
  if (secs < 60) return `${secs}s`
  const m = Math.floor(secs / 60)
  const s = secs % 60
  return `${m}m${String(s).padStart(2, '0')}s`
}

interface Entry {
  li: HTMLLIElement
  title: HTMLElement
  state: HTMLElement
  slot: HTMLElement | null
  wait: HTMLElement
  sig: string
}

const entries = new Map<string, Entry>()

function createEntry(item: ReviewListItem): Entry {
  const li = document.createElement('li')
  li.dataset.label = item.label
  const btn = document.createElement('button')
  btn.type = 'button'
  btn.className = 'mr-review-item'
  const title = document.createElement('span')
  title.className = 'mr-item-title'
  const state = document.createElement('span')
  state.className = 'mr-item-state'
  const wait = document.createElement('span')
  wait.className = 'mr-item-wait'
  btn.append(title, state, wait)
  btn.addEventListener('click', () => {
    void invoke('focus_review_window', { label: item.label })
  })
  li.appendChild(btn)
  return { li, title, state, slot: null, wait, sig: '' }
}

function updateEntry(entry: Entry, item: ReviewListItem) {
  const sig = [
    item.title || item.label,
    item.state,
    item.pinned && item.slot ? (SLOT_LABELS[item.slot] ?? item.slot) : '',
    formatWaiting(item.waiting_secs),
  ].join('|')
  if (sig === entry.sig) return
  entry.sig = sig

  const titleText = item.title || item.label
  if (entry.title.textContent !== titleText) entry.title.textContent = titleText
  if (entry.state.textContent !== item.state) entry.state.textContent = item.state
  entry.state.className = `mr-item-state${item.state === '预览中' ? ' is-preview' : ''}`

  const slotText = item.pinned && item.slot ? (SLOT_LABELS[item.slot] ?? item.slot) : ''
  if (slotText) {
    if (!entry.slot) {
      entry.slot = document.createElement('span')
      entry.slot.className = 'mr-item-slot'
      entry.wait.before(entry.slot)
    }
    if (entry.slot.textContent !== slotText) entry.slot.textContent = slotText
  } else {
    entry.slot?.remove()
    entry.slot = null
  }

  const waitText = formatWaiting(item.waiting_secs)
  if (entry.wait.textContent !== waitText) entry.wait.textContent = waitText
}

function renderReviewList(items: ReviewListItem[]) {
  const labels = items.map((item) => item.label)
  const labelSet = new Set(labels)

  for (const [label, entry] of entries) {
    if (!labelSet.has(label)) {
      entry.li.remove()
      entries.delete(label)
    }
  }

  for (const item of items) {
    let entry = entries.get(item.label)
    if (!entry) {
      entry = createEntry(item)
      entries.set(item.label, entry)
    }
    updateEntry(entry, item)
  }

  // 顺序未变时不要动 DOM：重排会销毁当前键盘焦点（2 秒轮询下是灾难）
  const currentOrder = Array.from(reviewListEl.children).map(
    (el) => (el as HTMLElement).dataset.label,
  )
  const orderUnchanged =
    currentOrder.length === labels.length &&
    currentOrder.every((label, i) => label === labels[i])
  if (!orderUnchanged) {
    for (const item of items) {
      reviewListEl.appendChild(entries.get(item.label)!.li)
    }
  }

  reviewListEmptyEl.hidden = items.length > 0
  const countText = items.length > 0 ? `${items.length} 个窗口` : ''
  if (inboxCountEl.textContent !== countText) inboxCountEl.textContent = countText
}

let loading = false

async function loadReviewList() {
  if (loading || document.hidden) return
  loading = true
  try {
    const items = await invoke<ReviewListItem[]>('get_review_list')
    renderReviewList(items)
  } catch {
    // 窗口正在创建/关闭时忽略本次刷新，下个周期重试
  } finally {
    loading = false
  }
}

void loadReviewList()
window.setInterval(() => void loadReviewList(), 2000)
document.addEventListener('visibilitychange', () => {
  if (!document.hidden) void loadReviewList()
})
