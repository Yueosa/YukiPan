<script setup>
import { reactive, ref, watch } from 'vue'
import { api } from '../api'
import { auth, ui, sse, connectEvents, toast } from '../store'
import { fmtBytes, fmtTime } from '../format'
import Modal from './Modal.vue'
import Icon from './Icon.vue'

const activeTab = ref('overview') // 'overview' | 'security' | 'sessions'

const quota = ref(null)
const loadingQuota = ref(false)

const health = reactive({
  testing: false,
  rttMs: null,
  ok: null,
  db: null,
  redis: null,
  version: '',
  error: '',
})

const pwForm = reactive({
  oldPassword: '',
  newPassword: '',
  confirmPassword: '',
  revokeOthers: true,
  busy: false,
  error: '',
})

const sessions = ref([])
const loadingSessions = ref(false)
const revokingId = ref('')

async function loadQuota() {
  loadingQuota.value = true
  try {
    quota.value = await api.get('/api/quota')
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    loadingQuota.value = false
  }
}

async function runSpeedtest() {
  health.testing = true
  health.error = ''
  const t0 = performance.now()
  try {
    const resp = await fetch('/api/health', { cache: 'no-store' })
    const rtt = Math.round(performance.now() - t0)
    const data = await resp.json()
    health.rttMs = rtt
    health.ok = Boolean(resp.ok && data.ok)
    health.db = Boolean(data.db)
    health.redis = Boolean(data.redis)
    health.version = data.version || ''
  } catch {
    health.ok = false
    health.error = '无法连接服务端'
  } finally {
    health.testing = false
  }
}

async function loadSessions() {
  loadingSessions.value = true
  try {
    sessions.value = await api.get('/api/auth/sessions')
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    loadingSessions.value = false
  }
}

async function submitPassword() {
  pwForm.error = ''
  if (!pwForm.oldPassword) {
    pwForm.error = '请输入当前密码'
    return
  }
  if (pwForm.newPassword.length < 6) {
    pwForm.error = '新密码长度至少 6 位'
    return
  }
  if (pwForm.newPassword !== pwForm.confirmPassword) {
    pwForm.error = '两次输入的新密码不一致'
    return
  }
  pwForm.busy = true
  try {
    const res = await api.post('/api/auth/password', {
      old_password: pwForm.oldPassword,
      new_password: pwForm.newPassword,
      revoke_others: pwForm.revokeOthers,
    })
    pwForm.oldPassword = ''
    pwForm.newPassword = ''
    pwForm.confirmPassword = ''
    const extra = res && res.revoked_others > 0 ? `，已注销其他 ${res.revoked_others} 台设备` : ''
    toast(`密码修改成功${extra}`)
    if (activeTab.value === 'sessions') loadSessions()
  } catch (e) {
    pwForm.error = e.message
  } finally {
    pwForm.busy = false
  }
}

async function revokeSession(id) {
  revokingId.value = id
  try {
    await api.post('/api/auth/sessions/revoke', { id })
    toast('已注销该设备会话')
    await loadSessions()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    revokingId.value = ''
  }
}

async function revokeAllOthers() {
  revokingId.value = 'ALL'
  try {
    const res = await api.post('/api/auth/sessions/revoke', { others_only: true })
    toast(res && res.revoked > 0 ? `已注销其他 ${res.revoked} 台设备` : '当前没有其他活跃设备')
    await loadSessions()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    revokingId.value = ''
  }
}

function pct(used, limit) {
  if (!limit || limit <= 0) return 0
  return Math.min(100, Math.round((used / limit) * 100))
}

function shortUa(ua) {
  if (!ua) return '未知客户端'
  if (ua.includes('Dart')) return 'YukiPan Flutter 客户端'
  if (ua.includes('Android')) return 'Android 浏览器'
  if (ua.includes('iPhone') || ua.includes('iPad')) return 'iOS 浏览器'
  if (ua.includes('Edg/')) return 'Edge 浏览器'
  if (ua.includes('Chrome/')) return 'Chrome 浏览器'
  if (ua.includes('Firefox/')) return 'Firefox 浏览器'
  if (ua.includes('Safari/')) return 'Safari 浏览器'
  return ua.slice(0, 48)
}

watch(
  () => ui.accountModalOpen,
  (open) => {
    if (open && auth.user) {
      activeTab.value = 'overview'
      loadQuota()
      runSpeedtest()
      loadSessions()
    }
  },
)
</script>

<template>
  <Modal v-if="ui.accountModalOpen && auth.user" title="账号与空间中心" wide @close="ui.accountModalOpen = false">
    <div class="ac-tabs">
      <button class="ac-tab" :class="{ 'ac-tab--active': activeTab === 'overview' }" @click="activeTab = 'overview'">
        <Icon name="layers" :size="14" />
        空间配额与测速
      </button>
      <button class="ac-tab" :class="{ 'ac-tab--active': activeTab === 'security' }" @click="activeTab = 'security'">
        <Icon name="shield" :size="14" />
        修改密码
      </button>
      <button class="ac-tab" :class="{ 'ac-tab--active': activeTab === 'sessions' }" @click="activeTab = 'sessions'; loadSessions()">
        <Icon name="activity" :size="14" />
        登录设备 ({{ sessions.length }})
      </button>
    </div>

    <!-- 1. 三空间配额 + 连接诊断 -->
    <section v-if="activeTab === 'overview'" class="ac-section">
      <div class="ac-user-bar">
        <img src="/favicon.jpg" alt="" class="ac-avatar" />
        <div>
          <div class="ac-username">{{ auth.user.username }}</div>
          <div class="mono ac-sub">实时同步 SSE：{{ sse.status === 'connected' ? '已连接' : sse.status === 'reconnecting' ? '重连中' : '连接中' }}</div>
        </div>
        <div class="ac-user-bar__btns">
          <button class="btn btn--ghost btn--small" @click="connectEvents(); toast('已触发 SSE 重连')">
            <Icon name="refresh" :size="13" />
            重连 SSE
          </button>
          <button class="btn btn--ghost btn--small" :disabled="health.testing" @click="runSpeedtest">
            <Icon name="activity" :size="13" />
            {{ health.testing ? '测速中…' : '连接测速' }}
          </button>
        </div>
      </div>

      <div v-if="health.rttMs !== null || health.error" class="ac-health mono">
        <template v-if="health.error">
          <span class="ac-bad">{{ health.error }}</span>
        </template>
        <template v-else>
          <span>延迟：<strong>{{ health.rttMs }} ms</strong></span>
          <span>数据库：<strong :class="health.db ? 'ac-ok' : 'ac-bad'">{{ health.db ? '正常' : '异常' }}</strong></span>
          <span>Redis：<strong :class="health.redis ? 'ac-ok' : 'ac-bad'">{{ health.redis ? '正常' : '降级放行' }}</strong></span>
          <span v-if="health.version">后端：<strong>v{{ health.version }}</strong></span>
        </template>
      </div>

      <div v-if="loadingQuota && !quota" class="mono ac-muted">加载三空间配额中…</div>
      <div v-else-if="quota" class="ac-quotas">
        <div
          v-for="row in [
            { key: 'private', label: '私有存储', data: quota.private },
            { key: 'images', label: '公开图床', data: quota.images },
            { key: 'guest', label: '访客空间', data: quota.guest },
          ]"
          :key="row.key"
          class="ac-qcard"
        >
          <div class="ac-qcard__top">
            <strong>{{ row.label }}</strong>
            <span class="mono">{{ fmtBytes(row.data.used) }} / {{ fmtBytes(row.data.limit) }} ({{ pct(row.data.used, row.data.limit) }}%)</span>
          </div>
          <div class="ac-qcard__track">
            <div
              class="ac-qcard__fill"
              :class="{ 'ac-qcard__fill--warn': pct(row.data.used, row.data.limit) >= 85 }"
              :style="{ width: `${pct(row.data.used, row.data.limit)}%` }"
            />
          </div>
        </div>
        <div class="ac-disk mono">
          <span>服务器磁盘可用：<strong>{{ fmtBytes(quota.disk.free) }}</strong></span>
          <span>保护红线：{{ fmtBytes(quota.disk.reserve) }}</span>
        </div>
      </div>
    </section>

    <!-- 2. 修改密码 -->
    <section v-if="activeTab === 'security'" class="ac-section">
      <form class="ac-form" @submit.prevent="submitPassword">
        <label class="ac-field">
          <span class="mono">当前密码</span>
          <input v-model="pwForm.oldPassword" class="input" type="password" autocomplete="current-password" required />
        </label>
        <label class="ac-field">
          <span class="mono">新密码（至少 6 位）</span>
          <input v-model="pwForm.newPassword" class="input" type="password" autocomplete="new-password" required minlength="6" />
        </label>
        <label class="ac-field">
          <span class="mono">确认新密码</span>
          <input v-model="pwForm.confirmPassword" class="input" type="password" autocomplete="new-password" required minlength="6" />
        </label>
        <label class="ac-check">
          <input v-model="pwForm.revokeOthers" type="checkbox" />
          <span>修改密码后自动注销其他设备会话</span>
        </label>
        <p v-if="pwForm.error" class="ac-bad">{{ pwForm.error }}</p>
        <div>
          <button class="btn btn--primary" type="submit" :disabled="pwForm.busy">
            {{ pwForm.busy ? '提交中…' : '保存新密码' }}
          </button>
        </div>
      </form>
    </section>

    <!-- 3. 活跃会话管理 -->
    <section v-if="activeTab === 'sessions'" class="ac-section">
      <div class="ac-sess-bar">
        <span class="mono ac-muted">共 {{ sessions.length }} 个有效登录会话</span>
        <button
          class="btn btn--ghost btn--small"
          :disabled="revokingId === 'ALL' || sessions.filter((s) => !s.is_current).length === 0"
          @click="revokeAllOthers"
        >
          注销全部其他设备
        </button>
      </div>
      <div v-if="loadingSessions" class="mono ac-muted">加载会话列表…</div>
      <ul v-else class="ac-sess-list">
        <li v-for="s in sessions" :key="s.id" class="ac-sess-item">
          <div class="ac-sess-info">
            <div class="ac-sess-title">
              <strong>{{ shortUa(s.user_agent) }}</strong>
              <span v-if="s.is_current" class="ac-badge mono">当前设备</span>
            </div>
            <div class="mono ac-sess-meta">
              <span>IP：{{ s.ip_address || '未知' }}</span>
              <span>最近活跃：{{ fmtTime(s.last_seen_at) }}</span>
              <span>到期：{{ fmtTime(s.expires_at) }}</span>
            </div>
          </div>
          <button
            v-if="!s.is_current"
            class="btn btn--ghost btn--small"
            :disabled="revokingId === s.id"
            @click="revokeSession(s.id)"
          >
            踢下线
          </button>
        </li>
      </ul>
    </section>
  </Modal>
</template>

<style scoped>
.ac-tabs {
  display: flex;
  gap: 6px;
  border-bottom: 1px solid var(--softer);
  padding-bottom: 12px;
  margin-bottom: 16px;
  flex-wrap: wrap;
}

.ac-tab {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 6px 12px;
  border: 1px solid transparent;
  border-radius: 7px;
  background: transparent;
  color: var(--muted);
  font: inherit;
  font-size: 13px;
  cursor: pointer;
}

.ac-tab--active {
  background: var(--paper);
  border-color: var(--soft);
  color: var(--ink);
  font-weight: 700;
}

.ac-section {
  display: flex;
  flex-direction: column;
  gap: 14px;
}

.ac-user-bar {
  display: flex;
  align-items: center;
  gap: 12px;
  flex-wrap: wrap;
}

.ac-avatar {
  width: 40px;
  height: 40px;
  border-radius: 50%;
  object-fit: cover;
  border: 1px solid var(--soft);
}

.ac-username {
  font-weight: 700;
  font-size: 15px;
}

.ac-sub,
.ac-muted {
  font-size: 12px;
  color: var(--muted);
}

.ac-user-bar__btns {
  margin-left: auto;
  display: flex;
  gap: 8px;
}

.ac-health {
  display: flex;
  flex-wrap: wrap;
  gap: 14px;
  padding: 10px 12px;
  border: 1px solid var(--softer);
  border-radius: 8px;
  background: var(--paper);
  font-size: 12px;
}

.ac-ok {
  color: #2f7d4d;
}

.ac-bad {
  color: var(--red);
  font-size: 13px;
}

.ac-quotas {
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.ac-qcard {
  padding: 10px 12px;
  border: 1px solid var(--softer);
  border-radius: 8px;
  background: var(--paper);
  display: flex;
  flex-direction: column;
  gap: 6px;
}

.ac-qcard__top {
  display: flex;
  justify-content: space-between;
  gap: 8px;
  font-size: 13px;
}

.ac-qcard__track {
  height: 6px;
  border-radius: 999px;
  background: var(--softer);
  overflow: hidden;
}

.ac-qcard__fill {
  height: 100%;
  background: var(--ink);
  border-radius: 999px;
  transition: width .3s ease;
}

.ac-qcard__fill--warn {
  background: var(--red);
}

.ac-disk {
  display: flex;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: 8px;
  font-size: 12px;
  color: var(--muted);
  padding: 2px 4px;
}

.ac-form {
  display: flex;
  flex-direction: column;
  gap: 12px;
  max-width: 420px;
}

.ac-field {
  display: flex;
  flex-direction: column;
  gap: 5px;
}

.ac-field .mono {
  font-size: 12px;
  color: var(--muted);
}

.ac-check {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-size: 13px;
  cursor: pointer;
}

.ac-sess-bar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
}

.ac-sess-list {
  list-style: none;
  margin: 0;
  padding: 0;
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.ac-sess-item {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 10px 12px;
  border: 1px solid var(--softer);
  border-radius: 8px;
  background: var(--paper);
}

.ac-sess-info {
  display: flex;
  flex-direction: column;
  gap: 4px;
  min-width: 0;
}

.ac-sess-title {
  display: flex;
  align-items: center;
  gap: 8px;
  font-size: 13.5px;
}

.ac-badge {
  font-size: 10.5px;
  padding: 1px 6px;
  border-radius: 999px;
  background: rgba(47, 125, 77, .14);
  color: #2f7d4d;
}

.ac-sess-meta {
  display: flex;
  flex-wrap: wrap;
  gap: 12px;
  font-size: 11.5px;
  color: var(--muted);
}
</style>
