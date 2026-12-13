<script setup>
import { computed, onMounted, reactive, ref, watch } from 'vue'
import { useRoute } from 'vue-router'
import { api } from '../api'
import { enqueueUploadBatch, makeGuestUploadRunner } from '../uploadQueue'
import { auth, toast, absoluteUrl, copyText, initAuth, syncRev } from '../store'
import {
  fmtBytes,
  fmtTime,
  groupGuestCode,
  isImageName,
  isPdfName,
  isTextName,
  normalizeGuestCode,
} from '../format'
import Icon from '../components/Icon.vue'
import LinkCard from '../components/LinkCard.vue'
import Countdown from '../components/Countdown.vue'
import Modal from '../components/Modal.vue'

const route = useRoute()

const TTL_OPTIONS = [
  { value: '30m', label: '30 分钟' },
  { value: '1h', label: '1 小时' },
  { value: '6h', label: '6 小时' },
  { value: '24h', label: '24 小时' },
  { value: '3d', label: '3 天' },
  { value: '7d', label: '7 天' },
]

const MAX_FILE = 50 * 1024 * 1024 // 50MB
const KEY_STORE = 'yukipan_guest_key'

// ---------- 密钥门（未登录访客或管理员切换到「访客视角」时使用） ----------
const gate = reactive({
  checking: true,
  entered: false,
  code: '',
  note: '',
  expiresAt: '',
  keyFiles: [], // 绑定在此密钥下的文件，持密钥访客可直接浏览下载
  input: '',
  error: '',
  busy: false,
})

function loadStoredKey() {
  try {
    return JSON.parse(sessionStorage.getItem(KEY_STORE) || 'null')
  } catch {
    return null
  }
}

function clearKey() {
  sessionStorage.removeItem(KEY_STORE)
  gate.entered = false
  gate.code = ''
  gate.note = ''
  gate.expiresAt = ''
  gate.keyFiles = []
}

async function loadKeyFiles(code) {
  try {
    const resp = await fetch('/api/guest/key-files', {
      headers: { 'X-Guest-Key': code },
    })
    const env = await resp.json()
    if (resp.ok && env?.success) {
      gate.note = env.data.note || ''
      gate.expiresAt = env.data.expires_at
      gate.keyFiles = env.data.items || []
    }
  } catch {
    // 兼容旧版后端
  }
}

function onCodeInput(e) {
  gate.input = groupGuestCode(e.target.value)
  gate.error = ''
}

async function enter() {
  const code = normalizeGuestCode(gate.input)
  if (code.length !== 8) {
    gate.error = '密钥是 8 位短码'
    return
  }
  if (gate.busy) return
  gate.busy = true
  gate.error = ''
  try {
    const data = await api.post('/api/guest/verify', { code })
    sessionStorage.setItem(KEY_STORE, JSON.stringify({ code, expires_at: data.expires_at, note: data.note || '' }))
    gate.entered = true
    gate.code = code
    gate.note = data.note || ''
    gate.expiresAt = data.expires_at
    gate.input = ''
    await loadKeyFiles(code)
  } catch (e) {
    gate.error = e.message
  } finally {
    gate.busy = false
  }
}

const dragDepth = ref(0)
const dragging = computed(() => dragDepth.value > 0)
const fileInput = ref(null)
const done = reactive([])

function pick() {
  fileInput.value?.click()
}

function onPick(e) {
  start(Array.from(e.target.files || []))
  e.target.value = ''
}

function onDrop(e) {
  dragDepth.value = 0
  start(Array.from(e.dataTransfer?.files || []))
}

function start(files) {
  const valid = []
  let oversized = 0
  for (const file of files) {
    if (file.size > MAX_FILE) {
      oversized++
      continue
    }
    valid.push(file)
  }
  if (oversized > 0) {
    toast(`跳过 ${oversized} 个超过 50MB 的文件`, 'error')
  }
  if (!valid.length) return
  const codeSnapshot = gate.code
  enqueueUploadBatch({
    space: 'guest',
    label: `访客上传 (${valid.length} 个)`,
    items: valid.map((file) => ({
      label: file.name,
      targetLabel: groupGuestCode(codeSnapshot),
      size: file.size,
      run: async (task) => {
        try {
          const data = await makeGuestUploadRunner(file, {
            admin: false,
            guestKey: codeSnapshot,
          })(task)
          done.unshift(data)
          return data
        } catch (e) {
          if (e && e.status === 403) {
            clearKey()
            gate.error = e.message || '密钥已失效'
            toast('密钥已失效，请重新输入', 'error')
          }
          throw e
        }
      },
    })),
    onDone: () => {
      if (gate.entered && gate.code) loadKeyFiles(gate.code)
      if (auth.user) {
        loadList(1)
        loadKeys()
      }
    },
  })
}

// ---------- 预览 (图片 / PDF / 文本) ----------
const preview = reactive({ open: false, name: '', url: '', kind: '', text: '', loading: false })

function canGuestPreview(name) {
  return isImageName(name) || isPdfName(name) || isTextName(name)
}

async function openGuestPreview(item) {
  preview.name = item.orig_name
  preview.url = item.url
  preview.kind = isImageName(item.orig_name) ? 'image' : isPdfName(item.orig_name) ? 'pdf' : 'text'
  preview.text = ''
  preview.open = true
  if (preview.kind === 'text') {
    if (item.size > 2 * 1024 * 1024) {
      preview.text = `文件较大（${fmtBytes(item.size)}），请下载后查看。`
      return
    }
    preview.loading = true
    try {
      const resp = await fetch(item.url)
      preview.text = resp.ok ? await resp.text() : `预览失败 (${resp.status})`
    } catch {
      preview.text = '预览加载失败'
    } finally {
      preview.loading = false
    }
  }
}

// ---------- 管理（登录后默认直接进入，支持筛选/转存/安全删除/续期/清理） ----------
const manage = reactive({
  open: false,
  tab: 'files', // 'files' | 'keys'
  items: [],
  total: 0,
  page: 1,
  loading: false,
  filterKeyId: '',
  filterQ: '',
  deleteTarget: null,
  deleting: false,
  clearConfirm: false,
  // 管理员直传弹窗（推入全局并发队列）
  uploadOpen: false,
  uploadFiles: [],
  uploadMode: 'none', // 'none' | 'existing' | 'new'
  uploadKeyId: '',
  uploadNewTtl: '24h',
  uploadNewNote: '',
  uploading: false,
  // 绑定/换绑密钥弹窗
  bindTarget: null,
  bindKeyId: '',
  binding: false,
  // 转存到私有/图床弹窗
  saveTarget: null,
  saveKind: 'private', // 'private' | 'gallery'
  saveDir: '',
  saveAlbumId: '',
  saveAlbums: [],
  saving: false,
})
const adminFileInput = ref(null)

let filterTimer = null
watch(
  () => manage.filterQ,
  () => {
    if (!auth.user || !manage.open) return
    if (filterTimer) clearTimeout(filterTimer)
    filterTimer = setTimeout(() => loadList(1), 250)
  },
)

watch(
  () => manage.filterKeyId,
  () => {
    if (auth.user && manage.open) loadList(1)
  },
)

async function loadList(p = 1) {
  manage.loading = true
  try {
    const data = await api.get('/api/guest/list', {
      page: p,
      per_page: 20,
      key_id: manage.filterKeyId || undefined,
      q: manage.filterQ.trim() || undefined,
    })
    manage.items = data.items
    manage.total = data.total
    manage.page = data.page
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    manage.loading = false
  }
}

function toggleManage() {
  manage.open = !manage.open
  if (manage.open) {
    loadList(1)
    loadKeys()
  }
}

function filterFilesByKey(k) {
  manage.filterKeyId = k.id
  manage.tab = 'files'
  loadList(1)
}

async function confirmDeleteItem() {
  const item = manage.deleteTarget
  if (!item || manage.deleting) return
  manage.deleting = true
  try {
    await api.post('/api/guest/delete', { id: item.id })
    toast('已删除')
    manage.deleteTarget = null
    if (manage.items.length === 1 && manage.page > 1) loadList(manage.page - 1)
    else loadList(manage.page)
    loadKeys()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    manage.deleting = false
  }
}

async function openSaveTo(item, kind) {
  manage.saveTarget = item
  manage.saveKind = kind
  manage.saveDir = ''
  manage.saveAlbumId = ''
  if (kind === 'gallery') {
    try {
      manage.saveAlbums = await api.get('/api/albums')
    } catch {
      manage.saveAlbums = []
    }
  }
}

async function doSaveTo() {
  const item = manage.saveTarget
  if (!item || manage.saving) return
  manage.saving = true
  try {
    if (manage.saveKind === 'private') {
      const res = await api.post('/api/guest/save-to-private', {
        id: item.id,
        dir_path: manage.saveDir.trim() || undefined,
      })
      toast(`已转存到私有存储：/${res.path}`)
    } else {
      const res = await api.post('/api/guest/save-to-gallery', {
        id: item.id,
        album_id: manage.saveAlbumId || undefined,
      })
      toast(res.deduped ? `相册「${res.album_name}」已存在该图` : `已转存到相册「${res.album_name}」`)
    }
    manage.saveTarget = null
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    manage.saving = false
  }
}

async function doClear() {
  try {
    const r = await api.post('/api/guest/clear')
    toast(`已清空 ${r.cleared} 条`)
    manage.clearConfirm = false
    loadList(1)
    loadKeys()
  } catch (e) {
    toast(e.message, 'error')
  }
}

// ---------- 密钥管理（支持取名 / 改名 / 续期 / 复制直达链接 / 吊销 / 清理历史） ----------
const keys = reactive({
  items: [],
  loading: false,
  ttl: '24h',
  note: '',
  busy: false,
  created: null,
  revokeTarget: null,
  revoking: false,
  renameTarget: null,
  renameValue: '',
  renaming: false,
  extendTarget: null,
  extendTtl: '24h',
  extending: false,
  pruning: false,
})

function keyDirectUrl(code) {
  return absoluteUrl(`/guest?key=${groupGuestCode(code)}`)
}

const activeKeys = computed(() =>
  keys.items.filter((k) => !k.revoked_at && new Date(k.expires_at).getTime() > Date.now()),
)

async function loadKeys() {
  keys.loading = true
  try {
    keys.items = (await api.get('/api/guest/keys')).items
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    keys.loading = false
  }
}

async function issueKey() {
  if (keys.busy) return
  keys.busy = true
  try {
    keys.created = await api.post('/api/guest/keys', {
      ttl: keys.ttl,
      note: keys.note.trim() || undefined,
    })
    keys.note = ''
    toast('密钥已签发')
    loadKeys()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    keys.busy = false
  }
}

function keyStatus(k) {
  if (k.revoked_at) return 'revoked'
  return new Date(k.expires_at).getTime() > Date.now() ? 'active' : 'expired'
}

const KEY_STATUS_TEXT = { active: '有效', expired: '已过期', revoked: '已吊销' }

function openRenameKey(k) {
  keys.renameTarget = k
  keys.renameValue = k.note || ''
}

async function doRenameKey() {
  if (!keys.renameTarget || keys.renaming) return
  keys.renaming = true
  try {
    await api.post('/api/guest/keys/rename', {
      id: keys.renameTarget.id,
      note: keys.renameValue.trim(),
    })
    toast('密钥名称已更新')
    keys.renameTarget = null
    loadKeys()
    loadList(manage.page)
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    keys.renaming = false
  }
}

function openExtendKey(k) {
  keys.extendTarget = k
  keys.extendTtl = '24h'
}

async function doExtendKey() {
  if (!keys.extendTarget || keys.extending) return
  keys.extending = true
  try {
    await api.post('/api/guest/keys/extend', {
      id: keys.extendTarget.id,
      ttl: keys.extendTtl,
    })
    toast('密钥与名下文件有效期已延长')
    keys.extendTarget = null
    loadKeys()
    loadList(manage.page)
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    keys.extending = false
  }
}

async function doPruneKeys() {
  if (keys.pruning) return
  keys.pruning = true
  try {
    const res = await api.post('/api/guest/keys/prune', {})
    toast(res.pruned > 0 ? `已清理 ${res.pruned} 条失效历史密钥` : '暂无可清理的失效密钥')
    loadKeys()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    keys.pruning = false
  }
}

async function doRevoke() {
  keys.revoking = true
  try {
    await api.post('/api/guest/keys/revoke', { id: keys.revokeTarget.id })
    toast('密钥已吊销')
    keys.revokeTarget = null
    loadKeys()
    loadList(1)
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    keys.revoking = false
  }
}

// 绑定/换绑文件密钥
function openBindKey(item) {
  manage.bindTarget = item
  manage.bindKeyId = item.key_id || ''
}

async function doBindKey() {
  if (!manage.bindTarget || manage.binding) return
  manage.binding = true
  try {
    await api.post('/api/guest/bind-key', {
      id: manage.bindTarget.id,
      key_id: manage.bindKeyId || null,
    })
    toast(manage.bindKeyId ? '已绑定密钥（有效期同步该密钥）' : '已解绑为独立 24h 链接')
    manage.bindTarget = null
    loadList(manage.page)
    loadKeys()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    manage.binding = false
  }
}

// 管理员直传（推入全局并发队列）
function openAdminUpload() {
  manage.uploadFiles = []
  manage.uploadMode = 'none'
  manage.uploadKeyId = activeKeys.value[0]?.id || ''
  manage.uploadNewTtl = '24h'
  manage.uploadNewNote = ''
  manage.uploadOpen = true
}

function onPickAdminFiles(e) {
  manage.uploadFiles = Array.from(e.target.files || [])
  e.target.value = ''
}

async function doAdminUpload() {
  if (!manage.uploadFiles.length || manage.uploading) return
  if (manage.uploadMode === 'existing' && !manage.uploadKeyId) {
    toast('请选择有效密钥', 'error')
    return
  }
  const validFiles = manage.uploadFiles.filter((f) => f.size <= MAX_FILE)
  const oversized = manage.uploadFiles.length - validFiles.length
  if (oversized > 0) {
    toast(`已跳过 ${oversized} 个超过 50MB 的文件`, 'error')
  }
  if (!validFiles.length) return

  manage.uploading = true
  let createdKeyId = ''
  let targetLabel = '免密直链'
  try {
    if (manage.uploadMode === 'new') {
      const k = await api.post('/api/guest/keys', {
        ttl: manage.uploadNewTtl,
        note: manage.uploadNewNote.trim() || undefined,
      })
      createdKeyId = k.id
      keys.created = k
      targetLabel = k.note || groupGuestCode(k.code)
    } else if (manage.uploadMode === 'existing') {
      const found = activeKeys.value.find((x) => x.id === manage.uploadKeyId)
      targetLabel = found ? (found.note || groupGuestCode(found.code)) : '绑定密钥'
    }
    const targetKeyId = manage.uploadMode === 'existing' ? manage.uploadKeyId : createdKeyId
    manage.uploadOpen = false
    enqueueUploadBatch({
      space: 'guest',
      label: `访客直传 (${validFiles.length} 个)`,
      items: validFiles.map((f) => ({
        label: f.name,
        targetLabel,
        size: f.size,
        run: makeGuestUploadRunner(f, {
          admin: true,
          keyId: targetKeyId,
        }),
      })),
      onDone: () => {
        loadList(1)
        loadKeys()
      },
    })
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    manage.uploading = false
  }
}

let initializedOnce = false

onMounted(async () => {
  if (!auth.ready) await initAuth()
  initializedOnce = true

  // 支持分享直达链接 /guest?key=XXXX-XXXX 自动解锁
  const urlKey = typeof route.query.key === 'string' ? normalizeGuestCode(route.query.key) : ''
  if (urlKey.length === 8) {
    try {
      const data = await api.post('/api/guest/verify', { code: urlKey })
      sessionStorage.setItem(KEY_STORE, JSON.stringify({ code: urlKey, expires_at: data.expires_at, note: data.note || '' }))
      gate.entered = true
      gate.code = urlKey
      gate.note = data.note || ''
      gate.expiresAt = data.expires_at
      await loadKeyFiles(urlKey)
      manage.open = false
      gate.checking = false
      if (auth.user) {
        loadList(1)
        loadKeys()
      }
      return
    } catch (e) {
      gate.input = groupGuestCode(urlKey)
      gate.error = e.message || '链接中的密钥无效或已过期'
      manage.open = false
      gate.checking = false
      return
    }
  }

  if (auth.user) {
    manage.open = true
    loadList(1)
    loadKeys()
  }
  const stored = loadStoredKey()
  if (stored && stored.code) {
    try {
      const data = await api.post('/api/guest/verify', { code: stored.code })
      gate.entered = true
      gate.code = stored.code
      gate.note = data.note || ''
      gate.expiresAt = data.expires_at
      await loadKeyFiles(stored.code)
    } catch {
      clearKey()
    }
  }
  gate.checking = false
})

watch(
  () => auth.user,
  (u) => {
    if (!initializedOnce) return
    if (u) {
      manage.open = true
      loadList(1)
      loadKeys()
    } else {
      manage.open = false
      manage.items = []
      manage.total = 0
      manage.page = 1
      keys.items = []
      keys.created = null
    }
  },
)

watch(
  () => syncRev.guest,
  () => {
    if (auth.user && manage.open) {
      loadList(manage.page)
      loadKeys()
    }
    if (gate.entered && gate.code) {
      loadKeyFiles(gate.code)
    }
  },
)
</script>

<template>
  <div class="page guest">
    <div class="guest__head">
      <div class="guest__head-text">
        <h1 class="page-title">访客空间</h1>
        <p class="muted guest__sub">
          <template v-if="manage.open && auth.user">管理访客文件与命名临时密钥；可随时为文件绑定或更换密钥。</template>
          <template v-else>持临时密钥上传或取回绑定在该密钥下的限时文件，不需要账号。</template>
        </p>
      </div>
      <div v-if="auth.user" class="guest__head-ops">
        <button v-if="manage.open" class="btn btn--primary" @click="openAdminUpload"><Icon name="upload" /> 上传文件</button>
        <button class="btn" @click="toggleManage">
          {{ manage.open ? '访客门禁视角' : '返回管理台' }}
        </button>
      </div>
    </div>

    <!-- 访客上传与取件视角 -->
    <template v-if="!manage.open">
      <div v-if="gate.checking" class="gate card">
        <p class="muted">检查密钥…</p>
      </div>
      <div v-else-if="!gate.entered" class="gate card">
        <Icon name="key" :size="30" class="gate__icon" />
        <p class="gate__main">这扇门需要临时密钥</p>
        <p class="gate__sub muted">向管理员要一枚 8 位短码，可上传文件并查看绑定在该密钥下的分享。</p>
        <form class="gate__form" @submit.prevent="enter">
          <input
            class="input gate__input"
            :value="gate.input"
            placeholder="XXXX-XXXX"
            maxlength="9"
            autocomplete="off"
            spellcheck="false"
            autofocus
            @input="onCodeInput"
          />
          <button class="btn btn--primary" type="submit" :disabled="gate.busy">
            {{ gate.busy ? '验证中…' : '进入' }}
          </button>
        </form>
        <p v-if="gate.error" class="gate__error">{{ gate.error }}</p>
      </div>

      <template v-else>
        <div class="keystate card">
          <Icon name="check" :size="13" class="keystate__icon" />
          <strong v-if="gate.note" class="keystate__name">{{ gate.note }}</strong>
          <span class="mono keystate__code">{{ groupGuestCode(gate.code) }}</span>
          <span class="muted keystate__at">有效期至 {{ fmtTime(gate.expiresAt) }}</span>
          <span class="keystate__remain">剩余 <Countdown :expires-at="gate.expiresAt" /></span>
          <button class="btn btn--ghost btn--small keystate__exit" title="退出当前密钥" @click="clearKey">
            <Icon name="close" :size="12" />
          </button>
        </div>

        <!-- 绑定在该密钥下的可取回文件 -->
        <section v-if="gate.keyFiles.length" class="keyfiles card">
          <div class="keyfiles__head mono">
            <span>该密钥下共有 {{ gate.keyFiles.length }} 个文件</span>
            <button class="btn btn--ghost btn--small" @click="loadKeyFiles(gate.code)"><Icon name="refresh" :size="12" /> 刷新</button>
          </div>
          <div v-for="f in gate.keyFiles" :key="f.id" class="keyfiles__row">
            <span class="keyfiles__name" :title="f.orig_name">{{ f.orig_name }}</span>
            <span class="mono muted">{{ fmtBytes(f.size) }}</span>
            <span class="guest__cell-ops">
              <button v-if="canGuestPreview(f.orig_name)" class="btn btn--ghost btn--small" title="预览" @click="openGuestPreview(f)"><Icon name="eye" :size="13" /></button>
              <button class="btn btn--ghost btn--small" title="复制链接" @click="copyText(absoluteUrl(f.url))"><Icon name="copy" :size="13" /></button>
              <a class="btn btn--ghost btn--small" :href="f.url" :download="f.orig_name" title="下载"><Icon name="download" :size="13" /></a>
            </span>
          </div>
        </section>

        <!-- 拖拽区 -->
        <div
          class="drop card"
          :class="{ 'drop--drag': dragging }"
          @dragenter.prevent="dragDepth++"
          @dragover.prevent
          @dragleave.prevent="dragDepth = Math.max(0, dragDepth - 1)"
          @drop.prevent="onDrop"
          @click="pick"
        >
          <Icon name="upload" :size="34" class="drop__icon" />
          <p class="drop__main">把文件拖到这里, 或点击选择</p>
          <p class="drop__sub mono">单个文件不超过 50MB · 图片 / pdf / zip / 7z / txt / md · 随密钥过期自动失效</p>
          <input ref="fileInput" type="file" multiple hidden @change="onPick" />
        </div>
      </template>

      <div v-if="done.length" class="guest__done">
        <LinkCard v-for="d in done" :key="d.url" :url="d.url" :expires-at="d.expires_at" :name="d.orig_name" />
      </div>
    </template>

    <!-- 管理员台（登录后默认直达） -->
    <template v-else>
      <div class="guest__tabs">
        <button class="guest__tab" :class="{ 'guest__tab--on': manage.tab === 'files' }" @click="manage.tab = 'files'">
          访客文件 <span class="mono">({{ manage.total }})</span>
        </button>
        <button class="guest__tab" :class="{ 'guest__tab--on': manage.tab === 'keys' }" @click="manage.tab = 'keys'">
          临时密钥 <span class="mono">({{ keys.items.length }})</span>
        </button>
      </div>

      <!-- 临时密钥 Tab -->
      <section v-if="manage.tab === 'keys'" class="keys card">
        <div class="keys__issue">
          <h2 class="keys__title">签发命名密钥</h2>
          <div class="keys__form">
            <input v-model="keys.note" class="input keys__note" placeholder="密钥名称（例如：给设计部传图）" maxlength="50" @keyup.enter="issueKey" />
            <select v-model="keys.ttl" class="input keys__ttl">
              <option v-for="o in TTL_OPTIONS" :key="o.value" :value="o.value">{{ o.label }}</option>
            </select>
            <button class="btn btn--primary" :disabled="keys.busy" @click="issueKey">
              <Icon name="plus" /> 签发密钥
            </button>
            <button class="btn btn--small" :disabled="keys.pruning" title="清理已过期或已吊销且无文件的历史密钥" @click="doPruneKeys">
              清理失效
            </button>
          </div>
        </div>

        <div v-if="keys.created" class="keys__created">
          <span class="keys__bigcode">{{ groupGuestCode(keys.created.code) }}</span>
          <span class="keys__created-meta">
            <strong v-if="keys.created.note" class="keys__created-note">{{ keys.created.note }}</strong>
            <span class="muted">有效期至 {{ fmtTime(keys.created.expires_at) }} · 剩余 <Countdown :expires-at="keys.created.expires_at" /></span>
          </span>
          <span class="keys__created-ops">
            <button class="btn btn--primary btn--small" @click="copyText(keyDirectUrl(keys.created.code))">
              <Icon name="link" :size="13" /> 复制直达链接
            </button>
            <button class="btn btn--small" @click="copyText(groupGuestCode(keys.created.code))">
              <Icon name="copy" :size="13" /> 复制短码
            </button>
            <button class="btn btn--ghost btn--small" @click="keys.created = null"><Icon name="close" :size="12" /></button>
          </span>
        </div>

        <div class="keys__thead mono">
          <span>名称</span>
          <span>短码</span>
          <span>剩余</span>
          <span>文件数</span>
          <span>状态</span>
          <span>操作</span>
        </div>
        <p v-if="!keys.items.length" class="guest__empty muted">{{ keys.loading ? '加载中…' : '还没有签发过密钥' }}</p>
        <div
          v-for="k in keys.items"
          :key="k.id"
          class="keys__row"
          :class="{ 'keys__row--dead': keyStatus(k) !== 'active' }"
        >
          <span class="keys__note-cell" :title="k.note">{{ k.note || '未命名密钥' }}</span>
          <span class="mono keys__code">{{ groupGuestCode(k.code) }}</span>
          <Countdown v-if="keyStatus(k) === 'active'" :expires-at="k.expires_at" />
          <span v-else class="mono muted">—</span>
          <button
            class="keys__count-btn mono"
            :disabled="!k.file_count"
            :title="k.file_count ? '点击查看该密钥下的文件' : '暂无文件'"
            @click="filterFilesByKey(k)"
          >
            {{ k.file_count }}
          </button>
          <span class="keys__status" :class="`keys__status--${keyStatus(k)}`">{{ KEY_STATUS_TEXT[keyStatus(k)] }}</span>
          <span class="guest__cell-ops">
            <button class="btn btn--ghost btn--small" title="改名" @click="openRenameKey(k)"><Icon name="pencil" :size="13" /></button>
            <button v-if="!k.revoked_at" class="btn btn--ghost btn--small" title="续期" @click="openExtendKey(k)"><Icon name="clock" :size="13" /></button>
            <button v-if="keyStatus(k) === 'active'" class="btn btn--ghost btn--small" title="复制直达链接" @click="copyText(keyDirectUrl(k.code))"><Icon name="link" :size="13" /></button>
            <button class="btn btn--ghost btn--small" title="复制短码" @click="copyText(groupGuestCode(k.code))"><Icon name="copy" :size="13" /></button>
            <button
              v-if="keyStatus(k) === 'active'"
              class="btn btn--ghost btn--small btn--danger"
              title="吊销"
              @click="keys.revokeTarget = k"
            >
              <Icon name="trash" :size="13" />
            </button>
          </span>
        </div>
      </section>

      <!-- 访客文件 Tab -->
      <template v-else>
        <div class="guest__adminbar">
          <div class="guest__filters">
            <span class="mono muted">共 {{ manage.total }} 条</span>
            <select v-model="manage.filterKeyId" class="input guest__fsel" aria-label="按密钥筛选">
              <option value="">全部密钥</option>
              <option v-for="k in keys.items" :key="k.id" :value="k.id">
                {{ k.note ? `${k.note} · ` : '' }}{{ groupGuestCode(k.code) }}
              </option>
            </select>
            <input v-model="manage.filterQ" class="input guest__fsearch" type="search" placeholder="搜索文件名 / IP / 密钥…" />
            <button v-if="manage.filterKeyId || manage.filterQ" class="btn btn--ghost btn--small" @click="manage.filterKeyId = ''; manage.filterQ = ''">
              重置
            </button>
          </div>
          <span class="guest__adminbar-right">
            <button class="btn btn--small" @click="loadList(manage.page); loadKeys()"><Icon name="refresh" :size="13" /> 刷新</button>
            <button class="btn btn--small btn--danger" :disabled="!manage.total" @click="manage.clearConfirm = true">
              <Icon name="trash" :size="13" /> 一键清空
            </button>
          </span>
        </div>
        <div class="guest__table card">
          <div class="guest__thead mono">
            <span>文件</span>
            <span>大小</span>
            <span>绑定密钥</span>
            <span>剩余</span>
            <span>操作</span>
          </div>
          <p v-if="!manage.items.length" class="guest__empty muted">{{ manage.loading ? '加载中…' : '访客空间暂无匹配文件 — 点击右上角「上传文件」或从私有存储分享过来' }}</p>
          <div v-for="it in manage.items" :key="it.id" class="guest__row">
            <div class="guest__cell-main">
              <span class="guest__cell-name" :title="it.orig_name">{{ it.orig_name }}</span>
              <span class="mono muted guest__cell-sub">{{ it.source_ip }} · 过期 {{ fmtTime(it.expires_at) }}</span>
            </div>
            <span class="mono muted">{{ fmtBytes(it.size) }}</span>
            <button class="guest__keybadge mono" title="点击绑定或更换密钥" @click="openBindKey(it)">
              <Icon name="key" :size="12" />
              <span v-if="it.key_code">{{ it.key_note ? `${it.key_note} · ` : '' }}{{ groupGuestCode(it.key_code) }}</span>
              <span v-else class="muted">仅免密直链 · 绑定密钥</span>
            </button>
            <Countdown :expires-at="it.expires_at" />
            <span class="guest__cell-ops">
              <button v-if="canGuestPreview(it.orig_name)" class="btn btn--ghost btn--small" title="预览" @click="openGuestPreview(it)"><Icon name="eye" :size="13" /></button>
              <button class="btn btn--ghost btn--small" title="转存到私有存储" @click="openSaveTo(it, 'private')"><Icon name="save" :size="13" /></button>
              <button v-if="isImageName(it.orig_name)" class="btn btn--ghost btn--small" title="转存到公开图床" @click="openSaveTo(it, 'gallery')"><Icon name="image" :size="13" /></button>
              <button class="btn btn--ghost btn--small" title="绑定/换绑密钥" @click="openBindKey(it)"><Icon name="key" :size="13" /></button>
              <button class="btn btn--ghost btn--small" title="复制链接" @click="copyText(absoluteUrl(it.url))"><Icon name="copy" :size="13" /></button>
              <a class="btn btn--ghost btn--small" :href="it.url" :download="it.orig_name" title="下载"><Icon name="download" :size="13" /></a>
              <button class="btn btn--ghost btn--small btn--danger" title="删除" @click="manage.deleteTarget = it"><Icon name="trash" :size="13" /></button>
            </span>
          </div>
        </div>
        <div v-if="manage.total > 20" class="guest__pager">
          <button class="btn btn--small" :disabled="manage.page <= 1" @click="loadList(manage.page - 1)">上一页</button>
          <span class="mono muted">{{ manage.page }} / {{ Math.max(1, Math.ceil(manage.total / 20)) }}</span>
          <button class="btn btn--small" :disabled="manage.page * 20 >= manage.total" @click="loadList(manage.page + 1)">下一页</button>
        </div>
      </template>
    </template>

    <!-- 管理员直传弹窗 -->
    <Modal v-if="manage.uploadOpen" title="上传到访客空间" @close="manage.uploadOpen = false">
      <div class="gmodal">
        <button class="btn" @click="adminFileInput?.click()"><Icon name="upload" /> 选择文件（≤ 50MB）</button>
        <input ref="adminFileInput" type="file" multiple hidden @change="onPickAdminFiles" />
        <p v-if="manage.uploadFiles.length" class="muted gmodal__hint">
          已选 {{ manage.uploadFiles.length }} 个：{{ manage.uploadFiles.slice(0, 3).map((f) => f.name).join('、') }}{{ manage.uploadFiles.length > 3 ? '…' : '' }}
        </p>
        <div class="gmodal__modes">
          <label><input v-model="manage.uploadMode" type="radio" value="none" /> 仅免密直链 (24h)</label>
          <label><input v-model="manage.uploadMode" type="radio" value="existing" :disabled="!activeKeys.length" /> 绑定已有密钥</label>
          <label><input v-model="manage.uploadMode" type="radio" value="new" /> 新建命名密钥</label>
        </div>
        <select v-if="manage.uploadMode === 'existing'" v-model="manage.uploadKeyId" class="input">
          <option v-for="k in activeKeys" :key="k.id" :value="k.id">
            {{ k.note ? `${k.note} · ` : '' }}{{ groupGuestCode(k.code) }}
          </option>
        </select>
        <div v-else-if="manage.uploadMode === 'new'" class="gmodal__new">
          <input v-model="manage.uploadNewNote" class="input" placeholder="密钥名称" maxlength="50" />
          <select v-model="manage.uploadNewTtl" class="input">
            <option v-for="o in TTL_OPTIONS" :key="o.value" :value="o.value">{{ o.label }}</option>
          </select>
        </div>
      </div>
      <template #footer>
        <button class="btn" @click="manage.uploadOpen = false">取消</button>
        <button class="btn btn--primary" :disabled="!manage.uploadFiles.length || manage.uploading" @click="doAdminUpload">
          加入上传队列
        </button>
      </template>
    </Modal>

    <!-- 延长密钥有效期 -->
    <Modal v-if="keys.extendTarget" title="延长密钥有效期" @close="keys.extendTarget = null">
      <div class="gmodal">
        <p class="muted gmodal__hint">
          为密钥 <strong class="mono">{{ groupGuestCode(keys.extendTarget.code) }}</strong>
          <template v-if="keys.extendTarget.note">（{{ keys.extendTarget.note }}）</template>
          延长有效期，其绑定的全部文件也会同步顺延：
        </p>
        <select v-model="keys.extendTtl" class="input">
          <option v-for="o in TTL_OPTIONS" :key="o.value" :value="o.value">顺延 +{{ o.label }}</option>
        </select>
      </div>
      <template #footer>
        <button class="btn" @click="keys.extendTarget = null">取消</button>
        <button class="btn btn--primary" :disabled="keys.extending" @click="doExtendKey">确认续期</button>
      </template>
    </Modal>

    <!-- 转存到私有存储 / 公开图床 -->
    <Modal v-if="manage.saveTarget" :title="manage.saveKind === 'private' ? '转存到私有存储' : '转存到公开图床'" @close="manage.saveTarget = null">
      <div class="gmodal">
        <p class="muted gmodal__hint">零拷贝转存「<strong>{{ manage.saveTarget.orig_name }}</strong>」，即使访客链接到期失效后依然安全保留。</p>
        <label v-if="manage.saveKind === 'private'" class="gmodal">
          <span class="mono muted">目标目录（留空存入根目录）</span>
          <input v-model="manage.saveDir" class="input" placeholder="例如：访客归档/2026" />
        </label>
        <label v-else class="gmodal">
          <span class="mono muted">目标相册</span>
          <select v-model="manage.saveAlbumId" class="input">
            <option value="">默认相册</option>
            <option v-for="a in manage.saveAlbums" :key="a.id" :value="a.id">{{ a.name }}</option>
          </select>
        </label>
      </div>
      <template #footer>
        <button class="btn" @click="manage.saveTarget = null">取消</button>
        <button class="btn btn--primary" :disabled="manage.saving" @click="doSaveTo">
          {{ manage.saving ? '转存中…' : '确认转存' }}
        </button>
      </template>
    </Modal>

    <!-- 单条删除二次确认 -->
    <Modal v-if="manage.deleteTarget" title="删除访客文件" @close="manage.deleteTarget = null">
      <p class="guest__confirm">确定删除「<strong>{{ manage.deleteTarget.orig_name }}</strong>」吗？外部链接会立即失效（私有存储或图床里的同内容文件不受影响）。</p>
      <template #footer>
        <button class="btn" @click="manage.deleteTarget = null">取消</button>
        <button class="btn btn--primary" :disabled="manage.deleting" @click="confirmDeleteItem">确认删除</button>
      </template>
    </Modal>

    <!-- 访客文件内联预览 -->
    <Modal v-if="preview.open" :title="preview.name" wide @close="preview.open = false">
      <div class="gpreview">
        <img v-if="preview.kind === 'image'" :src="preview.url" :alt="preview.name" class="gpreview__img" />
        <iframe v-else-if="preview.kind === 'pdf'" :src="preview.url" class="gpreview__pdf" title="PDF 预览" />
        <pre v-else class="gpreview__text">{{ preview.loading ? '加载中…' : preview.text }}</pre>
      </div>
      <template #footer>
        <a class="btn" :href="preview.url" :download="preview.name">下载</a>
        <button class="btn btn--primary" @click="preview.open = false">关闭</button>
      </template>
    </Modal>

    <!-- 绑定/换绑密钥 -->
    <Modal v-if="manage.bindTarget" title="绑定临时密钥" @close="manage.bindTarget = null">
      <div class="gmodal">
        <p class="muted gmodal__hint">为「<strong>{{ manage.bindTarget.orig_name }}</strong>」选择要绑定的有效密钥（文件有效期将同步该密钥）：</p>
        <select v-model="manage.bindKeyId" class="input">
          <option value="">仅免密直链 (24h，不绑密钥)</option>
          <option v-for="k in activeKeys" :key="k.id" :value="k.id">
            {{ k.note ? `${k.note} · ` : '' }}{{ groupGuestCode(k.code) }}
          </option>
        </select>
      </div>
      <template #footer>
        <button class="btn" @click="manage.bindTarget = null">取消</button>
        <button class="btn btn--primary" :disabled="manage.binding" @click="doBindKey">保存</button>
      </template>
    </Modal>

    <!-- 重命名密钥 -->
    <Modal v-if="keys.renameTarget" title="修改密钥名称" @close="keys.renameTarget = null">
      <input v-model="keys.renameValue" class="input" placeholder="输入密钥名称" maxlength="50" autofocus @keyup.enter="doRenameKey" />
      <template #footer>
        <button class="btn" @click="keys.renameTarget = null">取消</button>
        <button class="btn btn--primary" :disabled="keys.renaming" @click="doRenameKey">保存</button>
      </template>
    </Modal>

    <Modal v-if="manage.clearConfirm" title="一键清空" @close="manage.clearConfirm = false">
      <p class="guest__confirm">清空访客空间的全部 {{ manage.total }} 条文件? 链接会立刻失效。</p>
      <template #footer>
        <button class="btn" @click="manage.clearConfirm = false">取消</button>
        <button class="btn btn--primary" @click="doClear">全部清空</button>
      </template>
    </Modal>

    <Modal v-if="keys.revokeTarget" title="吊销密钥" @close="keys.revokeTarget = null">
      <p class="guest__confirm">
        吊销密钥 <strong class="mono">{{ keys.revokeTarget ? groupGuestCode(keys.revokeTarget.code) : '' }}</strong>?
        它会立刻不能上传, 并且<strong class="guest__danger">连带删除该密钥绑定的全部 {{ keys.revokeTarget?.file_count ?? 0 }} 个文件</strong>, 链接即刻失效。
      </p>
      <template #footer>
        <button class="btn" @click="keys.revokeTarget = null">取消</button>
        <button class="btn btn--primary" :disabled="keys.revoking" @click="doRevoke">吊销</button>
      </template>
    </Modal>
  </div>
</template>

<style scoped>
.guest__head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 14px;
  flex-wrap: wrap;
  margin-bottom: 22px;
}

.guest__head-text {
  min-width: 0;
  flex: 1;
}

.guest__sub {
  margin-top: 6px;
  font-size: 13.5px;
}

.guest__head-ops {
  display: flex;
  gap: 8px;
  flex-wrap: wrap;
}

.guest__tabs {
  display: inline-flex;
  border: 1px solid var(--soft);
  border-radius: 8px;
  overflow: hidden;
  background: var(--paper-raised);
  margin-bottom: 16px;
}

.guest__tab {
  padding: 8px 16px;
  border: 0;
  background: transparent;
  color: var(--muted);
  font-size: 13.5px;
  cursor: pointer;
}

.guest__tab--on {
  background: var(--ink);
  color: var(--paper);
  font-weight: 700;
}

.keyfiles {
  margin-bottom: 14px;
}

.keyfiles__head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 9px 14px;
  border-bottom: 1px solid var(--softer);
  color: var(--muted);
}

.keyfiles__row {
  display: grid;
  grid-template-columns: minmax(0, 1fr) auto auto;
  align-items: center;
  gap: 10px;
  padding: 8px 14px;
  border-bottom: 1px solid var(--softer);
  font-size: 13.5px;
}

.keyfiles__row:last-child {
  border-bottom: 0;
}

.keyfiles__name {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.drop {
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 12px;
  padding: 56px 20px;
  border-style: dashed;
  border-width: 1.5px;
  cursor: pointer;
  text-align: center;
  transition: border-color .25s var(--ease-out), background .25s var(--ease-out);
}

.drop:hover,
.drop--drag {
  border-color: var(--red);
  background: rgba(228, 60, 74, .04);
}

.drop__icon {
  color: var(--muted);
}

.drop__main {
  font-size: 16px;
}

.drop__sub {
  color: var(--muted);
}

.guest__uploads {
  margin-top: 16px;
  padding: 6px 16px;
}

.guest__urow {
  display: grid;
  grid-template-columns: minmax(120px, 1fr) auto minmax(100px, 200px) auto;
  align-items: center;
  gap: 12px;
  padding: 8px 0;
  border-bottom: 1px solid var(--softer);
  font-size: 13px;
}

.guest__urow:last-child {
  border-bottom: 0;
}

.guest__uname {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.guest__uerr {
  grid-column: 2 / 4;
  color: var(--red);
  font-size: 12.5px;
}

.guest__done {
  margin-top: 18px;
  display: flex;
  flex-direction: column;
  gap: 12px;
}

.guest__adminbar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  margin-bottom: 12px;
}

.guest__adminbar-right {
  display: flex;
  gap: 8px;
}

.guest__thead {
  display: grid;
  grid-template-columns: minmax(0, 1fr) 82px minmax(140px, 200px) 80px max-content;
  gap: 12px;
  padding: 10px 16px;
  border-bottom: 1px solid var(--ink);
  color: var(--muted);
  text-transform: uppercase;
  letter-spacing: .08em;
}

.guest__row {
  display: grid;
  grid-template-columns: minmax(0, 1fr) 82px minmax(140px, 200px) 80px max-content;
  gap: 12px;
  align-items: center;
  padding: 9px 16px;
  border-bottom: 1px solid var(--softer);
  font-size: 13.5px;
}

.guest__row:last-child {
  border-bottom: 0;
}

.guest__cell-main {
  min-width: 0;
  display: flex;
  flex-direction: column;
  gap: 2px;
}

.guest__cell-name {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  font-weight: 600;
}

.guest__cell-sub {
  font-size: 10.5px;
}

.guest__keybadge {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  padding: 3px 8px;
  border: 1px solid var(--soft);
  border-radius: 999px;
  background: var(--paper);
  cursor: pointer;
  overflow: hidden;
  max-width: 100%;
}

.guest__keybadge span {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.guest__keybadge:hover {
  border-color: var(--ink);
}

.guest__cell-ops {
  display: flex;
  gap: 2px;
  justify-self: end;
}

.guest__empty {
  padding: 40px 16px;
  text-align: center;
}

.guest__pager {
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 14px;
  padding: 18px 0;
}

.guest__confirm {
  font-size: 14px;
  line-height: 1.7;
}

.guest__danger {
  color: var(--red);
}

.gate {
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 12px;
  padding: 52px 20px;
  text-align: center;
}

.gate__icon {
  color: var(--muted);
}

.gate__main {
  font: 700 1.15rem var(--font-display);
}

.gate__sub {
  font-size: 13px;
  margin-top: -6px;
}

.gate__form {
  display: flex;
  gap: 10px;
  margin-top: 8px;
  width: min(320px, 100%);
}

.gate__input {
  flex: 1;
  font: 16px var(--font-mono);
  letter-spacing: .12em;
  text-align: center;
  text-transform: uppercase;
}

.gate__error {
  font-size: 13px;
  color: var(--red);
}

.keystate {
  display: flex;
  align-items: center;
  gap: 10px;
  flex-wrap: wrap;
  padding: 10px 14px;
  margin-bottom: 14px;
  border-left: 3px solid var(--ink);
  font-size: 13px;
}

.keystate__icon {
  color: var(--red);
  flex: none;
}

.keystate__code {
  letter-spacing: .1em;
}

.keystate__at {
  font-size: 12px;
}

.keystate__remain {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  font-size: 12px;
  color: var(--muted);
  margin-left: auto;
}

.keys__issue {
  display: flex;
  align-items: center;
  gap: 14px;
  flex-wrap: wrap;
  padding: 14px 16px;
  border-bottom: 1px solid var(--ink);
}

.keys__title {
  font: 700 1.05rem var(--font-display);
}

.keys__form {
  display: flex;
  gap: 10px;
  align-items: center;
  flex: 1;
  flex-wrap: wrap;
  justify-content: flex-end;
}

.keys__ttl {
  width: 110px;
  flex: none;
}

.keys__note {
  flex: 1;
  min-width: 180px;
  max-width: 280px;
}

.keys__created {
  display: flex;
  align-items: center;
  gap: 16px;
  flex-wrap: wrap;
  padding: 14px 16px;
  border-bottom: 1px solid var(--softer);
  border-left: 3px solid var(--red);
  background: rgba(228, 60, 74, .04);
}

.keys__bigcode {
  font: 700 1.45rem var(--font-mono);
  letter-spacing: .14em;
}

.keys__created-meta {
  display: flex;
  flex-direction: column;
  gap: 3px;
  font-size: 12.5px;
  flex: 1;
  min-width: 180px;
}

.keys__created-ops {
  display: flex;
  gap: 8px;
  align-items: center;
}

.keys__thead {
  display: grid;
  grid-template-columns: minmax(0, 1fr) 118px 90px 64px 70px max-content;
  gap: 12px;
  padding: 10px 16px;
  border-bottom: 1px solid var(--ink);
  color: var(--muted);
  text-transform: uppercase;
  letter-spacing: .08em;
}

.keys__row {
  display: grid;
  grid-template-columns: minmax(0, 1fr) 118px 90px 64px 70px max-content;
  gap: 12px;
  align-items: center;
  padding: 9px 16px;
  border-bottom: 1px solid var(--softer);
  font-size: 13.5px;
}

.keys__row:last-child {
  border-bottom: 0;
}

.keys__row--dead {
  opacity: .5;
}

.keys__note-cell {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  font-weight: 600;
}

.keys__code {
  letter-spacing: .08em;
}

.keys__status {
  font-size: 12px;
}

.keys__status--revoked {
  text-decoration: line-through;
  color: var(--muted);
}

.gmodal {
  display: flex;
  flex-direction: column;
  gap: 12px;
}

.gmodal__hint {
  font-size: 13px;
  line-height: 1.5;
}

.gmodal__modes {
  display: flex;
  gap: 14px;
  flex-wrap: wrap;
  font-size: 13px;
}

.gmodal__modes input {
  accent-color: var(--red);
}

.gmodal__new {
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.guest__filters {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
}

.guest__fsel {
  max-width: 210px;
  padding: 5px 8px;
  font-size: 12.5px;
}

.guest__fsearch {
  width: 190px;
  padding: 5px 9px;
  font-size: 12.5px;
}

.keys__count-btn {
  border: 0;
  background: none;
  color: var(--ink);
  text-decoration: underline;
  cursor: pointer;
  text-align: left;
  padding: 0;
}

.keys__count-btn:disabled {
  color: var(--muted);
  text-decoration: none;
  cursor: default;
}

.gpreview {
  display: flex;
  justify-content: center;
}

.gpreview__img {
  max-width: 100%;
  max-height: 68vh;
  object-fit: contain;
}

.gpreview__pdf {
  width: 100%;
  height: 68vh;
  border: 1px solid var(--softer);
  border-radius: 6px;
  background: #fff;
}

.gpreview__text {
  width: 100%;
  max-height: 56vh;
  overflow: auto;
  margin: 0;
  padding: 14px;
  background: rgba(24, 23, 18, .04);
  border: 1px solid var(--softer);
  font: 12.5px/1.7 var(--font-mono);
  white-space: pre-wrap;
  word-break: break-all;
}

@media (max-width: 720px) {
  .guest__thead,
  .keys__thead {
    display: none;
  }

  .guest__row {
    grid-template-columns: minmax(0, 1fr) auto;
    gap: 6px 10px;
    padding: 10px 12px;
  }

  .guest__cell-ops {
    grid-column: 1 / -1;
    justify-self: start;
  }

  .keys__row {
    grid-template-columns: minmax(0, 1fr) auto;
    gap: 6px 10px;
    padding: 10px 12px;
  }
}
</style>
