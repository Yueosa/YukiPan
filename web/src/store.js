// 登录态、SSE 多端实时同步与全局提示 (轻量 reactive store, 不引状态库)
import { reactive, watch } from 'vue'
import { api } from './api'

export const auth = reactive({
  user: null,
  ready: false,
})

export const ui = reactive({
  accountModalOpen: false,
})

// SSE 实时同步 revision 计数器：各视图 watch 对应空间后静默刷新
export const syncRev = reactive({
  photos: 0,
  files: 0,
  guest: 0,
  quota: 0,
})

export const sse = reactive({
  status: 'idle', // 'idle' | 'connecting' | 'connected' | 'reconnecting'
  authed: false,
})

let eventSource = null
const pendingTimers = Object.create(null)

function bumpSpace(space) {
  if (!(space in syncRev)) return
  if (pendingTimers[space]) return
  pendingTimers[space] = setTimeout(() => {
    delete pendingTimers[space]
    syncRev[space] += 1
  }, 250)
}

export function disconnectEvents() {
  if (eventSource) {
    eventSource.close()
    eventSource = null
  }
  sse.status = 'idle'
}

export function connectEvents() {
  if (typeof EventSource === 'undefined') return
  disconnectEvents()
  sse.status = 'connecting'
  const es = new EventSource('/api/events')
  eventSource = es

  es.addEventListener('ready', (e) => {
    sse.status = 'connected'
    try {
      const data = JSON.parse(e.data || '{}')
      sse.authed = Boolean(data.authed)
    } catch {
      sse.authed = Boolean(auth.user)
    }
  })

  es.addEventListener('sync', (e) => {
    try {
      const ev = JSON.parse(e.data || '{}')
      if (ev.space) bumpSpace(ev.space)
    } catch {
      // 忽略畸形帧
    }
  })

  es.addEventListener('resync', () => {
    bumpSpace('photos')
    if (auth.user) {
      bumpSpace('files')
      bumpSpace('guest')
      bumpSpace('quota')
    }
  })

  es.onerror = () => {
    if (eventSource !== es) return
    sse.status = 'reconnecting'
  }
}

let initPromise = null

// 路由守卫首次进受保护页时调用; 缓存单例 Promise 防并发双请求; 401 属正常 (未登录), 不触发跳登录回调。
export function initAuth() {
  if (initPromise) return initPromise
  initPromise = (async () => {
    try {
      auth.user = await api.get('/api/auth/me', undefined, { skipAuthRedirect: true })
    } catch {
      auth.user = null
    } finally {
      auth.ready = true
      connectEvents()
    }
  })()
  return initPromise
}

// 登录/退出切换时重连 SSE，让流在公开与全空间事件之间自动升级/降级
watch(
  () => Boolean(auth.user),
  () => {
    if (auth.ready) connectEvents()
  },
)

export async function logout() {
  try {
    await api.post('/api/auth/logout')
  } catch {
    // 有没有会话都算退出
  }
  auth.user = null
}

// ---------- toast ----------
let seq = 0
export const toasts = reactive([])

export function toast(message, kind = 'info', duration) {
  const id = ++seq
  toasts.push({ id, message, kind })
  const ttl = duration ?? (kind === 'error' ? 6000 : 3500)
  setTimeout(() => {
    const i = toasts.findIndex((t) => t.id === id)
    if (i >= 0) toasts.splice(i, 1)
  }, ttl)
}

export async function copyText(text) {
  try {
    await navigator.clipboard.writeText(text)
    toast('已复制到剪贴板')
  } catch {
    // 剪贴板 API 不可用 (非安全上下文) 时退到 execCommand
    const ta = document.createElement('textarea')
    ta.value = text
    document.body.appendChild(ta)
    ta.select()
    document.execCommand('copy')
    ta.remove()
    toast('已复制到剪贴板')
  }
}

export function absoluteUrl(path) {
  return `${location.origin}${path}`
}
