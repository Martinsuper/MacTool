/**
 * WKWebView bridge shim replacing the Tauri APIs used by the original
 * Tauri frontend (core invoke, event listen, window, plugin-dialog).
 *
 * Contract with the Swift host:
 * - Before page load the host injects window.__MR_NATIVE__ (true) and
 *   window.__MR_LABEL__ (string).
 * - invoke() posts { id, cmd, args } to
 *   window.webkit.messageHandlers.bridge and settles when the host calls
 *   back window.__MR_resolve(id, value) / window.__MR_reject(id, message).
 *   Those callbacks are installed below so the host can evaluate them
 *   directly in the page.
 * - listen() registers callbacks dispatched by
 *   window.__MR_emit(event, payload).
 */

type Listener = (e: { payload: any }) => void

interface PendingCall {
  resolve: (value: any) => void
  reject: (reason?: any) => void
}

let nextId = 1
const pending = new Map<number, PendingCall>()
const listeners = new Map<string, Set<Listener>>()

function installNativeCallbacks(): void {
  const w = window as any
  w.__MR_resolve = (id: number, value: any): void => {
    const call = pending.get(id)
    if (!call) return
    pending.delete(id)
    call.resolve(value)
  }
  w.__MR_reject = (id: number, message: any): void => {
    const call = pending.get(id)
    if (!call) return
    pending.delete(id)
    call.reject(message instanceof Error ? message : typeof message === 'string' ? new Error(message) : message)
  }
  w.__MR_emit = (event: string, payload: any): void => {
    const callbacks = listeners.get(event)
    if (!callbacks) return
    for (const cb of [...callbacks]) {
      cb({ payload })
    }
  }
}

installNativeCallbacks()

export function invoke<T = any>(cmd: string, args?: Record<string, unknown>): Promise<T> {
  const id = nextId++
  return new Promise<T>((resolve, reject) => {
    pending.set(id, { resolve, reject })
    const handler = (window as any).webkit?.messageHandlers?.bridge
    if (!handler || typeof handler.postMessage !== 'function') {
      pending.delete(id)
      reject(new Error(`WKWebView bridge unavailable for command: ${cmd}`))
      return
    }
    try {
      handler.postMessage({ id, cmd, args: args ?? {} })
    } catch (error) {
      pending.delete(id)
      reject(error)
    }
  })
}

export function listen<T = any>(
  event: string,
  cb: (e: { payload: T }) => void,
): Promise<void> {
  let callbacks = listeners.get(event)
  if (!callbacks) {
    callbacks = new Set()
    listeners.set(event, callbacks)
  }
  callbacks.add(cb as Listener)
  return Promise.resolve()
}

export function getCurrentWindow(): { label: string } {
  const label = (window as any).__MR_LABEL__
  return { label: typeof label === 'string' && label ? label : 'main' }
}

export function openDialog(options?: unknown): Promise<string | null> {
  return invoke('dialog_open', { options })
}

export function saveDialog(options?: unknown): Promise<string | null> {
  return invoke('dialog_save', { options })
}
