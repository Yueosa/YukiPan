<script setup>
import { computed, onMounted, reactive, ref, watch } from 'vue'
import { useRouter } from 'vue-router'
import { api, fsFileUrl, fsThumbUrl } from '../api'
import { xhrUpload } from '../upload'
import { hashFile } from '../hash'
import {
  extractFromInput,
  extractFromDrop,
  makeUniqueName,
  remapRootFolder,
  checkBlobsInBatches,
  formatExistingLocations,
  validateFolderName,
} from '../folder'
import { toast, absoluteUrl, copyText, syncRev } from '../store'
import { fmtBytes, fmtTime, groupGuestCode, isImageName, isTextName, isVideoName, joinPath } from '../format'
import Icon from '../components/Icon.vue'
import Modal from '../components/Modal.vue'
import LinkCard from '../components/LinkCard.vue'
import ConflictModal from '../components/ConflictModal.vue'

const router = useRouter()

// ---------- 浏览状态 ----------
const currentPath = ref('') // 相对根, 无首尾斜杠, '' 为根
const entries = ref([])
const loading = ref(false)
const error = ref('')
const quota = ref(null)
const dragDepth = ref(0)
const dragging = computed(() => dragDepth.value > 0)
const viewMode = ref(localStorage.getItem('yukipan_files_view') || 'list') // 'list' | 'card'
let refreshSeq = 0

function setViewMode(mode) {
  viewMode.value = mode
  localStorage.setItem('yukipan_files_view', mode)
}

// 多选状态
const selected = reactive(new Set())
const selectedEntries = computed(() => entries.value.filter((e) => selected.has(e.name)))
const allSelected = computed(() => entries.value.length > 0 && selected.size === entries.value.length)

function toggleSelect(name) {
  if (selected.has(name)) selected.delete(name)
  else selected.add(name)
}

function toggleSelectAll() {
  if (allSelected.value) {
    selected.clear()
  } else {
    entries.value.forEach((e) => selected.add(e.name))
  }
}

function clearSelection() {
  selected.clear()
}

const crumbs = computed(() => {
  const segs = currentPath.value ? currentPath.value.split('/') : []
  return segs.map((name, i) => ({ name, path: segs.slice(0, i + 1).join('/') }))
})

async function refresh(silent = false) {
  const seq = ++refreshSeq
  const pathSnapshot = currentPath.value
  if (!silent) {
    loading.value = true
    error.value = ''
  }
  try {
    const list = await api.get('/api/fs/list', { path: pathSnapshot })
    if (seq !== refreshSeq) return
    entries.value = list
    const names = new Set(list.map((e) => e.name))
    for (const s of Array.from(selected)) {
      if (!names.has(s)) selected.delete(s)
    }
  } catch (e) {
    if (seq !== refreshSeq) return
    if (!silent) error.value = e.message
  } finally {
    if (seq === refreshSeq && !silent) loading.value = false
  }
}

async function refreshQuota() {
  try {
    quota.value = await api.get('/api/quota')
  } catch {
    quota.value = null
  }
}

function go(path) {
  currentPath.value = path
  selected.clear()
  refresh()
}

onMounted(() => {
  refresh()
  refreshQuota()
})

watch(() => syncRev.files, () => refresh(true))
watch(() => syncRev.quota, () => refreshQuota())

// ---------- 上传（文件 + 文件夹 + 拖拽 + 预检冲突弹窗） ----------
const instantTry = ref(true)
const uploads = reactive([])
const fileInput = ref(null)
const folderInput = ref(null)

const precheck = reactive({
  active: false,
  text: '',
})

const conflict = reactive({
  open: false,
  totalFiles: 0,
  dirConflicts: [],
  nameConflicts: [],
  contentDuplicates: [],
  pending: null, // { basePath, items, existingByDir, nameConflictKeys, contentDupKeys }
})

const uploadStats = computed(() => {
  let done = 0
  let errorCount = 0
  let skipped = 0
  let active = 0
  for (const t of uploads) {
    if (t.phase === 'done') done++
    else if (t.phase === 'error') errorCount++
    else if (t.phase === 'skipped') skipped++
    else active++
  }
  return { total: uploads.length, done, error: errorCount, skipped, active }
})

function pickFiles() {
  fileInput.value?.click()
}

function pickFolder() {
  folderInput.value?.click()
}

function onPickFiles(e) {
  const extracted = extractFromInput(e.target.files || [])
  e.target.value = ''
  if (extracted.items.length) prepareUploads(extracted)
}

function onPickFolder(e) {
  const extracted = extractFromInput(e.target.files || [])
  e.target.value = ''
  if (extracted.items.length) prepareUploads(extracted)
  else toast('所选文件夹为空', 'error')
}

async function onDrop(e) {
  dragDepth.value = 0
  try {
    const extracted = await extractFromDrop(e.dataTransfer)
    if (extracted.items.length) prepareUploads(extracted)
  } catch (err) {
    toast(err.message || '读取拖入内容失败', 'error')
  }
}

async function fetchDirNames(dirPath, cache) {
  if (cache.has(dirPath)) return cache.get(dirPath)
  try {
    const list = await api.get('/api/fs/list', { path: dirPath })
    const set = new Set(list.map((e) => e.name))
    cache.set(dirPath, set)
    return set
  } catch {
    const set = new Set()
    cache.set(dirPath, set)
    return set
  }
}

async function prepareUploads(extracted) {
  if (precheck.active) {
    toast('正在预检上一批文件，请稍候', 'error')
    return
  }
  const basePath = currentPath.value
  const items = extracted.items.map((it, idx) => ({
    ...it,
    key: `${idx}:${it.relPath}`,
    sha256: '',
  }))

  precheck.active = true
  precheck.text = `正在检查目录与文件 (${items.length} 个)…`

  try {
    const dirCache = new Map()
    const baseExisting = await fetchDirNames(basePath, dirCache)

    // 1. 同名顶层目录冲突检测（强制手动改名；合并同批非冲突顶层名防互撞）
    const dirConflicts = []
    const conflictedRoots = new Set()
    const batchTopNames = new Set(items.filter((x) => !x.rootFolder).map((x) => x.name))
    for (const rootName of extracted.rootFolders) {
      if (baseExisting.has(rootName)) {
        conflictedRoots.add(rootName)
        const forbidden = new Set(baseExisting)
        for (const r of extracted.rootFolders) forbidden.add(r)
        for (const n of batchTopNames) forbidden.add(n)
        dirConflicts.push({
          original: rootName,
          existingNames: forbidden,
        })
      }
    }

    // 2. 同名文件检测（针对未发生顶层目录冲突的路径，检查目标云端目录已有文件 + 同批重名）
    const existingByDir = new Map()
    const previewExistingByDir = new Map()
    const nameConflicts = []
    const nameConflictKeys = new Set()

    for (const item of items) {
      if (item.rootFolder && conflictedRoots.has(item.rootFolder)) {
        // 顶层目录将强制改名为全新云端目录，目录内不会与旧云端文件撞名
        continue
      }
      const targetDir = item.relDir ? joinPath(basePath, item.relDir) : basePath
      if (!existingByDir.has(targetDir)) {
        const set = await fetchDirNames(targetDir, dirCache)
        existingByDir.set(targetDir, new Set(set))
        previewExistingByDir.set(targetDir, new Set(set))
      }
      const existing = previewExistingByDir.get(targetDir)
      if (existing.has(item.name)) {
        const renamedPreview = makeUniqueName(item.name, existing)
        nameConflictKeys.add(item.key)
        nameConflicts.push({
          key: item.key,
          relPath: item.relPath,
          name: item.name,
          renamedPreview,
        })
      } else {
        existing.add(item.name)
      }
    }

    // 3. 计算 SHA-256 并向后端批量查重（同时复用给秒传，不重复算哈希）
    const hashes = []
    for (let i = 0; i < items.length; i++) {
      const item = items[i]
      precheck.text = `正在计算校验和并查重 (${i + 1} / ${items.length})…`
      if (item.file.size > 0) {
        item.sha256 = await hashFile(item.file)
        hashes.push(item.sha256)
      }
    }
    const matches = hashes.length ? await checkBlobsInBatches(hashes) : {}
    const contentDuplicates = []
    const contentDupKeys = new Set()
    for (const item of items) {
      const info = item.sha256 ? matches[item.sha256] : null
      if (info && (info.private_paths?.length || info.images?.length)) {
        contentDupKeys.add(item.key)
        contentDuplicates.push({
          key: item.key,
          relPath: item.relPath,
          name: item.name,
          locations: formatExistingLocations(info),
        })
      }
    }

    precheck.active = false
    precheck.text = ''

    const pending = {
      basePath,
      items,
      existingByDir,
      nameConflictKeys,
      contentDupKeys,
    }

    if (dirConflicts.length || nameConflicts.length || contentDuplicates.length) {
      conflict.totalFiles = items.length
      conflict.dirConflicts = dirConflicts
      conflict.nameConflicts = nameConflicts
      conflict.contentDuplicates = contentDuplicates
      conflict.pending = pending
      conflict.open = true
      return
    }

    await executeUploadPlan(pending, {
      dirRenames: {},
      namePolicy: 'rename',
      contentPolicy: 'upload',
    })
  } catch (err) {
    precheck.active = false
    precheck.text = ''
    toast(err.message || '上传预检失败', 'error')
  }
}

function onConflictCancel() {
  conflict.open = false
  conflict.pending = null
}

async function onConflictConfirm(decision) {
  const pending = conflict.pending
  conflict.open = false
  conflict.pending = null
  if (!pending) return
  await executeUploadPlan(pending, decision)
}

let uploadSeq = 0

async function executeUploadPlan(pending, decision) {
  const { basePath, items, existingByDir, nameConflictKeys, contentDupKeys } = pending
  const workingNamesByDir = new Map()
  for (const [k, v] of existingByDir.entries()) {
    workingNamesByDir.set(k, new Set(v))
  }

  const planned = []
  const skippedList = []
  const dirsToCreate = new Set()

  for (const raw of items) {
    const item = remapRootFolder(raw, decision.dirRenames || {})
    const isNameDup = nameConflictKeys.has(item.key)
    const isContentDup = contentDupKeys.has(item.key)

    if (isContentDup && decision.contentPolicy === 'skip') {
      skippedList.push({ relPath: item.relPath, reason: '内容已存在，已跳过' })
      continue
    }
    if (isNameDup && decision.namePolicy === 'skip') {
      skippedList.push({ relPath: item.relPath, reason: '同名文件，已取消上传' })
      continue
    }

    const targetDir = item.relDir ? joinPath(basePath, item.relDir) : basePath
    if (item.relDir) {
      dirsToCreate.add(targetDir)
    }

    if (!workingNamesByDir.has(targetDir)) {
      workingNamesByDir.set(targetDir, new Set())
    }
    const nameSet = workingNamesByDir.get(targetDir)
    let finalName = item.name
    if (nameSet.has(finalName)) {
      finalName = makeUniqueName(finalName, nameSet)
    } else {
      nameSet.add(finalName)
    }

    planned.push({
      ...item,
      targetDir,
      finalName,
      displayName: item.relDir ? `${item.relDir}/${finalName}` : finalName,
    })
  }

  // 把跳过的条目也简要记在队列末尾方便用户查看，若全跳过则直接提醒
  if (!planned.length) {
    toast(`已跳过全部 ${skippedList.length} 个文件`)
    return
  }

  // 按深度升序创建目标目录（文件夹批量上传传 exist_ok: true 幂等建子目录）
  const sortedDirs = Array.from(dirsToCreate).sort((a, b) => a.split('/').length - b.split('/').length)
  for (const dir of sortedDirs) {
    try {
      await api.post('/api/fs/mkdir', { path: dir, exist_ok: true })
    } catch (e) {
      toast(`创建目录 ${dir} 失败：${e.message}`, 'error')
      return
    }
  }
  if (sortedDirs.length) refresh()

  let okCount = 0
  let errCount = 0

  for (const item of planned) {
    const task = reactive({
      id: ++uploadSeq,
      name: item.displayName,
      size: item.file.size,
      phase: 'upload', // hash | upload | done | error | skipped
      progress: 0,
      note: '',
      error: '',
      cancelled: false,
      abort: null,
    })
    uploads.unshift(task)

    try {
      let sha256 = item.sha256 || ''
      if (instantTry.value && item.file.size > 0) {
        if (!sha256) {
          task.phase = 'hash'
          sha256 = await hashFile(item.file, {
            onProgress: (done, total) => {
              task.progress = total ? (done / total) * 100 : 100
            },
            shouldCancel: () => task.cancelled,
          })
        }
        try {
          await api.post('/api/fs/instant', {
            path: item.targetDir,
            name: item.finalName,
            sha256,
            size: item.file.size,
          })
          task.phase = 'done'
          task.progress = 100
          task.note = '秒传'
          okCount++
          if (item.targetDir === currentPath.value) refresh()
          continue
        } catch (e) {
          if (e.status !== 404) throw e
        }
      }

      task.phase = 'upload'
      task.progress = 0
      const q = new URLSearchParams({ path: item.targetDir })
      if (sha256) q.set('sha256', sha256)
      const up = xhrUpload(`/api/fs/upload?${q.toString()}`, item.file, {
        filename: item.finalName,
        onProgress: (loaded, total) => {
          task.progress = total ? (loaded / total) * 100 : 0
        },
      })
      task.abort = up.abort
      await up.promise
      task.phase = 'done'
      task.progress = 100
      if (item.finalName !== item.name) task.note = `已改名为 ${item.finalName}`
      okCount++
      if (item.targetDir === currentPath.value) refresh()
    } catch (e) {
      task.phase = 'error'
      task.error = task.cancelled ? '已取消' : e.message
      errCount++
    }
  }

  refresh()
  refreshQuota()
  const parts = [`成功 ${okCount} 个`]
  if (skippedList.length) parts.push(`跳过 ${skippedList.length} 个`)
  if (errCount) parts.push(`失败 ${errCount} 个`)
  toast(`上传完成：${parts.join('，')}`, errCount ? 'error' : 'info')
}

function cancelUpload(task) {
  task.cancelled = true
  if (task.abort) task.abort()
  if (task.phase !== 'done') {
    task.phase = 'error'
    task.error = '已取消'
  }
}

function dismissUpload(task) {
  const i = uploads.findIndex((t) => t.id === task.id)
  if (i >= 0) uploads.splice(i, 1)
}

function clearFinishedUploads() {
  for (let i = uploads.length - 1; i >= 0; i--) {
    if (uploads[i].phase === 'done' || uploads[i].phase === 'error' || uploads[i].phase === 'skipped') {
      uploads.splice(i, 1)
    }
  }
}

// ---------- 条目操作 ----------
const downloadUrl = (e) => fsFileUrl('download', joinPath(currentPath.value, e.name))
const previewUrl = (e) => fsFileUrl('preview', joinPath(currentPath.value, e.name))
const thumbUrl = (e) => fsThumbUrl(joinPath(currentPath.value, e.name))

function canPreview(e) {
  return !e.is_dir && (isImageName(e.name) || isVideoName(e.name) || isTextName(e.name))
}

function onEntryClick(e) {
  if (e.is_dir) go(joinPath(currentPath.value, e.name))
  else if (canPreview(e)) openPreview(e)
  else toast('该类型不支持页内预览, 请下载查看')
}

// 预览
const preview = reactive({ open: false, entry: null, kind: '', text: '', loading: false })

async function openPreview(e) {
  preview.open = true
  preview.entry = e
  preview.kind = isImageName(e.name) ? 'image' : isVideoName(e.name) ? 'video' : 'text'
  preview.text = ''
  if (preview.kind === 'text') {
    if (e.size > 2 * 1024 * 1024) {
      preview.text = `文件较大（${fmtBytes(e.size)}），为防止页面卡顿不支持全文预览，请点击下方「下载」查看。`
      return
    }
    preview.loading = true
    try {
      const resp = await fetch(previewUrl(e), { credentials: 'same-origin' })
      preview.text = resp.ok ? await resp.text() : `预览失败 (${resp.status})`
    } catch {
      preview.text = '预览加载失败'
    } finally {
      preview.loading = false
    }
  }
}

// 新建目录
const mkdir = reactive({ open: false, name: '', busy: false })

async function doMkdir() {
  const name = mkdir.name.trim()
  const err = validateFolderName(name)
  if (err) {
    toast(err, 'error')
    return
  }
  mkdir.busy = true
  try {
    await api.post('/api/fs/mkdir', { path: joinPath(currentPath.value, name) })
    mkdir.open = false
    mkdir.name = ''
    toast('目录已创建')
    refresh()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    mkdir.busy = false
  }
}

// 重命名
const rename = reactive({ open: false, entry: null, name: '', busy: false })

function openRename(e) {
  rename.entry = e
  rename.name = e.name
  rename.open = true
}

async function doRename() {
  const name = rename.name.trim()
  if (!name || name === rename.entry.name) {
    rename.open = false
    return
  }
  const err = validateFolderName(name)
  if (err) {
    toast(err, 'error')
    return
  }
  rename.busy = true
  try {
    await api.post('/api/fs/move', {
      from: joinPath(currentPath.value, rename.entry.name),
      to: joinPath(currentPath.value, name),
    })
    rename.open = false
    toast('已重命名')
    refresh()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    rename.busy = false
  }
}

// 移动（支持单条 + 批量）
const move = reactive({ open: false, entries: [], target: '', dirs: [], busy: false })

async function loadMoveDirs() {
  try {
    const list = await api.get('/api/fs/list', { path: move.target })
    move.dirs = list.filter((x) => x.is_dir)
  } catch (e) {
    toast(e.message, 'error')
  }
}

function openMove(e) {
  move.entries = [e]
  move.target = ''
  move.open = true
  loadMoveDirs()
}

function openBatchMove() {
  if (!selectedEntries.value.length) return
  move.entries = [...selectedEntries.value]
  move.target = ''
  move.open = true
  loadMoveDirs()
}

async function doMove() {
  move.busy = true
  let ok = 0
  let failed = 0
  for (const entry of move.entries) {
    const from = joinPath(currentPath.value, entry.name)
    const to = joinPath(move.target, entry.name)
    if (from === to || (entry.is_dir && (move.target === from || move.target.startsWith(from + '/')))) {
      failed++
      toast(`「${entry.name}」不能移动到原处或自身内部`, 'error')
      continue
    }
    try {
      await api.post('/api/fs/move', { from, to })
      ok++
    } catch (e) {
      failed++
      toast(`移动「${entry.name}」失败：${e.message}`, 'error')
    }
  }
  move.busy = false
  if (ok > 0) {
    move.open = false
    clearSelection()
    toast(move.entries.length > 1 ? `已移动 ${ok} 项${failed ? `，失败 ${failed} 项` : ''}` : '已移动')
    refresh()
  }
}

// 删除（支持单条 + 批量）
const del = reactive({ open: false, entries: [], busy: false })

function openDelete(e) {
  del.entries = [e]
  del.open = true
}

function openBatchDelete() {
  if (!selectedEntries.value.length) return
  del.entries = [...selectedEntries.value]
  del.open = true
}

async function doDelete() {
  del.busy = true
  let ok = 0
  let failed = 0
  for (const entry of del.entries) {
    try {
      await api.post('/api/fs/delete', {
        path: joinPath(currentPath.value, entry.name),
        recursive: entry.is_dir,
      })
      ok++
    } catch (e) {
      failed++
      toast(`删除「${entry.name}」失败：${e.message}`, 'error')
    }
  }
  del.busy = false
  del.open = false
  clearSelection()
  if (ok > 0) {
    toast(del.entries.length > 1 ? `已删除 ${ok} 项${failed ? `，失败 ${failed} 项` : ''}` : '已删除')
    refresh()
    refreshQuota()
  }
}

// ---------- 分享到图床（单图 / 整目录 / 多选批量） ----------
const shareImg = reactive({
  open: false,
  mode: 'single', // 'single' | 'dir' | 'batch'
  entries: [],
  albums: [],
  targetType: 'existing', // 'existing' | 'new'
  albumId: '',
  albumName: '',
  recursive: true,
  skipDuplicateName: true,
  busy: false,
  singleResult: null,
  batchResult: null,
})

async function loadAlbumsForShare() {
  try {
    shareImg.albums = await api.get('/api/albums')
  } catch (err) {
    toast(err.message, 'error')
  }
}

async function openShareImages(e) {
  shareImg.mode = 'single'
  shareImg.entries = [e]
  shareImg.targetType = 'existing'
  shareImg.albumId = ''
  shareImg.albumName = ''
  shareImg.singleResult = null
  shareImg.batchResult = null
  shareImg.open = true
  await loadAlbumsForShare()
}

async function openShareDir(e) {
  shareImg.mode = 'dir'
  shareImg.entries = [e]
  shareImg.targetType = 'new'
  shareImg.albumId = ''
  shareImg.albumName = e.name
  shareImg.recursive = true
  shareImg.skipDuplicateName = true
  shareImg.singleResult = null
  shareImg.batchResult = null
  shareImg.open = true
  await loadAlbumsForShare()
}

async function openBatchShareImages() {
  if (!selectedEntries.value.length) return
  const list = [...selectedEntries.value]
  if (list.length === 1 && list[0].is_dir) {
    return openShareDir(list[0])
  }
  shareImg.mode = 'batch'
  shareImg.entries = list
  shareImg.targetType = 'existing'
  shareImg.albumId = ''
  shareImg.albumName = ''
  shareImg.recursive = true
  shareImg.skipDuplicateName = true
  shareImg.singleResult = null
  shareImg.batchResult = null
  shareImg.open = true
  await loadAlbumsForShare()
}

async function doShareImages() {
  if (shareImg.targetType === 'new' && !shareImg.albumName.trim()) {
    toast('请输入目标相册名', 'error')
    return
  }
  shareImg.busy = true
  try {
    if (shareImg.mode === 'single' && shareImg.targetType === 'existing') {
      const img = await api.post('/api/images/share', {
        path: joinPath(currentPath.value, shareImg.entries[0].name),
        album_id: shareImg.albumId || undefined,
      })
      shareImg.singleResult = img
      toast(img.deduped ? '该相册已有这张图' : '已分享到图床')
    } else if (shareImg.mode === 'dir') {
      const payload = {
        path: joinPath(currentPath.value, shareImg.entries[0].name),
        recursive: shareImg.recursive,
        skip_duplicate_name: shareImg.skipDuplicateName,
      }
      if (shareImg.targetType === 'existing') {
        if (shareImg.albumId) payload.album_id = shareImg.albumId
      } else {
        payload.album_name = shareImg.albumName.trim()
      }
      const res = await api.post('/api/images/share-dir', payload)
      shareImg.batchResult = res
      toast(`已分享 ${res.shared} 张到相册「${res.album.name}」`)
    } else {
      const payload = {
        paths: shareImg.entries.map((e) => joinPath(currentPath.value, e.name)),
        recursive: shareImg.recursive,
        skip_duplicate_name: shareImg.skipDuplicateName,
      }
      if (shareImg.targetType === 'existing') {
        if (shareImg.albumId) payload.album_id = shareImg.albumId
      } else {
        payload.album_name = shareImg.albumName.trim()
      }
      const res = await api.post('/api/images/share-batch', payload)
      shareImg.batchResult = res
      clearSelection()
      toast(`已分享 ${res.shared} 张到相册「${res.album.name}」`)
    }
    refreshQuota()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    shareImg.busy = false
  }
}

// 分享到访客（支持独立链接 / 绑定已有密钥 / 新建命名密钥）
const shareGuest = reactive({
  open: false,
  entry: null,
  mode: 'none', // 'none' | 'existing' | 'new'
  keys: [],
  keyId: '',
  newKeyTtl: '1h',
  newKeyNote: '',
  busy: false,
  result: null,
})

async function openShareGuest(e) {
  shareGuest.entry = e
  shareGuest.mode = 'none'
  shareGuest.keyId = ''
  shareGuest.newKeyTtl = '1h'
  shareGuest.newKeyNote = ''
  shareGuest.result = null
  shareGuest.open = true
  try {
    const resp = await api.get('/api/guest/keys')
    const now = Date.now()
    shareGuest.keys = (resp.items || []).filter(
      (k) => !k.revoked_at && new Date(k.expires_at).getTime() > now,
    )
    if (shareGuest.keys.length) {
      shareGuest.keyId = shareGuest.keys[0].id
    }
  } catch {
    shareGuest.keys = []
  }
}

async function doShareGuest() {
  if (!shareGuest.entry || shareGuest.busy) return
  if (shareGuest.mode === 'existing' && !shareGuest.keyId) {
    toast('请选择要绑定的有效密钥', 'error')
    return
  }
  shareGuest.busy = true
  try {
    const payload = { path: joinPath(currentPath.value, shareGuest.entry.name) }
    if (shareGuest.mode === 'existing') {
      payload.key_id = shareGuest.keyId
    } else if (shareGuest.mode === 'new') {
      payload.new_key_ttl = shareGuest.newKeyTtl
      payload.new_key_note = shareGuest.newKeyNote.trim() || undefined
    }
    shareGuest.result = await api.post('/api/guest/share', payload)
    toast('已分享到访客空间')
    refreshQuota()
  } catch (err) {
    toast(err.message, 'error')
  } finally {
    shareGuest.busy = false
  }
}
</script>

<template>
  <div class="page files">
    <!-- 面包屑 + 配额 -->
    <div class="files__top">
      <nav class="crumbs" aria-label="路径">
        <button class="crumbs__item" :class="{ 'crumbs__item--here': !currentPath }" @click="go('')">根目录</button>
        <template v-for="c in crumbs" :key="c.path">
          <span class="crumbs__sep">/</span>
          <button class="crumbs__item" :class="{ 'crumbs__item--here': c.path === currentPath }" @click="go(c.path)">
            {{ c.name }}
          </button>
        </template>
      </nav>
      <div v-if="quota" class="files__quota mono" :title="`磁盘剩余 ${fmtBytes(quota.disk.free)}`">
        <span>私有 {{ fmtBytes(quota.private.used) }} / {{ fmtBytes(quota.private.limit) }}</span>
        <span class="rail files__quota-rail">
          <span
            class="rail__fill"
            :style="{ '--p': quota.private.limit ? Math.min(quota.private.used / quota.private.limit, 1) : 0 }"
          />
        </span>
      </div>
    </div>

    <!-- 工具栏 -->
    <div class="files__bar">
      <button class="btn btn--primary" @click="pickFiles"><Icon name="upload" /> 上传文件</button>
      <button class="btn" @click="pickFolder"><Icon name="folderUp" /> 上传文件夹</button>
      <button class="btn" @click="mkdir.open = true"><Icon name="plus" /> 新建目录</button>
      <label class="files__instant">
        <input v-model="instantTry" type="checkbox" />
        <span>秒传尝试</span>
      </label>
      <span class="files__hint muted">支持拖拽文件或整个文件夹进来</span>
      <div class="viewswitch" role="group" aria-label="布局切换">
        <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': viewMode === 'list' }" title="列表模式" @click="setViewMode('list')">
          <Icon name="list" :size="14" />
        </button>
        <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': viewMode === 'card' }" title="卡片模式" @click="setViewMode('card')">
          <Icon name="grid" :size="14" />
        </button>
      </div>
      <input ref="fileInput" type="file" multiple hidden @change="onPickFiles" />
      <input ref="folderInput" type="file" webkitdirectory directory multiple hidden @change="onPickFolder" />
    </div>

    <!-- 预检状态条 -->
    <div v-if="precheck.active" class="precheck card mono">
      <span>{{ precheck.text }}</span>
    </div>

    <!-- 多选批量操作栏 -->
    <div v-if="selectedEntries.length" class="batchbar card">
      <span class="batchbar__count mono">已选 {{ selectedEntries.length }} 项</span>
      <div class="batchbar__ops">
        <button class="btn btn--primary btn--small" @click="openBatchShareImages">
          <Icon name="image" :size="13" /> 分享到图床相册
        </button>
        <button class="btn btn--small" @click="openBatchMove">
          <Icon name="move" :size="13" /> 移动
        </button>
        <button class="btn btn--small btn--danger" @click="openBatchDelete">
          <Icon name="trash" :size="13" /> 删除
        </button>
        <button class="btn btn--ghost btn--small" @click="clearSelection">取消选择</button>
      </div>
    </div>

    <!-- 上传任务 -->
    <div v-if="uploads.length" class="uploads card">
      <div class="uploads__head mono">
        <span>
          上传队列：完成 {{ uploadStats.done }} / {{ uploadStats.total }}
          <template v-if="uploadStats.error"> · 失败 {{ uploadStats.error }}</template>
        </span>
        <button v-if="uploadStats.done + uploadStats.error > 0" class="btn btn--ghost btn--small" @click="clearFinishedUploads">
          清除已结束
        </button>
      </div>
      <div class="uploads__body">
        <div v-for="t in uploads" :key="t.id" class="uploads__row">
          <span class="uploads__name" :title="t.name">{{ t.name }}</span>
          <span class="uploads__phase mono">
            <template v-if="t.phase === 'hash'">计算哈希 {{ Math.round(t.progress) }}%</template>
            <template v-else-if="t.phase === 'upload'">上传中 {{ Math.round(t.progress) }}%</template>
            <template v-else-if="t.phase === 'done'">{{ t.note || '完成' }}</template>
            <template v-else>{{ t.error }}</template>
          </span>
          <span class="rail uploads__rail">
            <span
              class="rail__fill"
              :class="{ 'uploads__fill--error': t.phase === 'error' }"
              :style="{ '--p': (t.phase === 'done' ? 100 : t.progress) / 100 }"
            />
          </span>
          <button
            v-if="t.phase === 'hash' || t.phase === 'upload'"
            class="btn btn--ghost btn--small"
            @click="cancelUpload(t)"
          >
            取消
          </button>
          <button v-else class="btn btn--ghost btn--small" @click="dismissUpload(t)">
            <Icon name="close" :size="12" />
          </button>
        </div>
      </div>
    </div>

    <!-- 列表 / 卡片网格 (拖拽区) -->
    <div
      class="files__list card"
      :class="{ 'files__list--drag': dragging }"
      @dragenter.prevent="dragDepth++"
      @dragover.prevent
      @dragleave.prevent="dragDepth = Math.max(0, dragDepth - 1)"
      @drop.prevent="onDrop"
    >
      <div v-if="loading" class="rail files__loading"><span class="rail__fill" style="--p: .6" /></div>
      <div class="files__head mono">
        <label class="files__chk">
          <input type="checkbox" :checked="allSelected" :disabled="!entries.length" @change="toggleSelectAll" />
        </label>
        <span>名称</span>
        <span v-if="viewMode === 'list'" class="files__col-size">大小</span>
        <span v-if="viewMode === 'list'" class="files__col-time">修改时间</span>
        <span class="files__col-ops">{{ viewMode === 'list' ? '操作' : `共 ${entries.length} 项` }}</span>
      </div>
      <p v-if="error" class="files__empty">{{ error }}</p>
      <p v-else-if="!loading && !entries.length" class="files__empty">空目录 — 拖些文件或文件夹进来吧</p>

      <!-- 列表模式 -->
      <template v-else-if="viewMode === 'list'">
        <div
          v-for="e in entries"
          :key="e.name"
          class="entry"
          :class="{ 'entry--selected': selected.has(e.name) }"
        >
          <label class="files__chk" @click.stop>
            <input type="checkbox" :checked="selected.has(e.name)" @change="toggleSelect(e.name)" />
          </label>
          <button class="entry__name" :title="e.name" @click="onEntryClick(e)">
            <img v-if="!e.is_dir && isImageName(e.name)" :src="thumbUrl(e)" alt="" class="entry__thumb" loading="lazy" />
            <Icon v-else :name="e.is_dir ? 'folder' : 'file'" class="entry__icon" :class="{ 'entry__icon--dir': e.is_dir }" />
            <span>{{ e.name }}</span>
          </button>
          <span class="files__col-size mono">{{ e.is_dir ? '目录' : fmtBytes(e.size) }}</span>
          <span class="files__col-time mono">{{ fmtTime(e.modified) }}</span>
          <span class="files__col-ops">
            <template v-if="e.is_dir">
              <button class="btn btn--ghost btn--small" title="整目录分享到图床" @click="openShareDir(e)"><Icon name="image" /></button>
            </template>
            <template v-else>
              <a class="btn btn--ghost btn--small" :href="downloadUrl(e)" download title="下载"><Icon name="download" /></a>
              <button v-if="canPreview(e)" class="btn btn--ghost btn--small" title="预览" @click="openPreview(e)"><Icon name="eye" /></button>
              <button v-if="isImageName(e.name)" class="btn btn--ghost btn--small" title="分享到图床" @click="openShareImages(e)"><Icon name="image" /></button>
              <button class="btn btn--ghost btn--small" title="分享到访客" @click="openShareGuest(e)"><Icon name="share" /></button>
            </template>
            <button class="btn btn--ghost btn--small" title="重命名" @click="openRename(e)"><Icon name="pencil" /></button>
            <button class="btn btn--ghost btn--small" title="移动" @click="openMove(e)"><Icon name="move" /></button>
            <button class="btn btn--ghost btn--small btn--danger" title="删除" @click="openDelete(e)"><Icon name="trash" /></button>
          </span>
        </div>
      </template>

      <!-- 卡片模式 -->
      <div v-else class="files__grid">
        <article
          v-for="e in entries"
          :key="e.name"
          class="fcard card"
          :class="{ 'fcard--selected': selected.has(e.name) }"
        >
          <div class="fcard__cover" @click="onEntryClick(e)">
            <img v-if="!e.is_dir && isImageName(e.name)" :src="thumbUrl(e)" :alt="e.name" loading="lazy" />
            <Icon v-else :name="e.is_dir ? 'folder' : 'file'" :size="32" class="fcard__icon" :class="{ 'entry__icon--dir': e.is_dir }" />
            <label class="fcard__chk" @click.stop>
              <input type="checkbox" :checked="selected.has(e.name)" @change="toggleSelect(e.name)" />
            </label>
          </div>
          <div class="fcard__body">
            <button class="fcard__name" :title="e.name" @click="onEntryClick(e)">{{ e.name }}</button>
            <span class="mono muted">{{ e.is_dir ? '目录' : fmtBytes(e.size) }}</span>
            <div class="fcard__ops">
              <button v-if="e.is_dir" class="btn btn--ghost btn--small" title="整目录分享到图床" @click="openShareDir(e)"><Icon name="image" :size="13" /></button>
              <template v-else>
                <a class="btn btn--ghost btn--small" :href="downloadUrl(e)" download title="下载"><Icon name="download" :size="13" /></a>
                <button v-if="isImageName(e.name)" class="btn btn--ghost btn--small" title="分享到图床" @click="openShareImages(e)"><Icon name="image" :size="13" /></button>
                <button class="btn btn--ghost btn--small" title="分享到访客" @click="openShareGuest(e)"><Icon name="share" :size="13" /></button>
              </template>
              <button class="btn btn--ghost btn--small" title="重命名" @click="openRename(e)"><Icon name="pencil" :size="13" /></button>
              <button class="btn btn--ghost btn--small" title="移动" @click="openMove(e)"><Icon name="move" :size="13" /></button>
              <button class="btn btn--ghost btn--small btn--danger" title="删除" @click="openDelete(e)"><Icon name="trash" :size="13" /></button>
            </div>
          </div>
        </article>
      </div>
    </div>

    <!-- 上传前冲突 / 已存在提醒弹窗 -->
    <ConflictModal
      :open="conflict.open"
      kind-label="目录"
      :total-files="conflict.totalFiles"
      :dir-conflicts="conflict.dirConflicts"
      :name-conflicts="conflict.nameConflicts"
      :content-duplicates="conflict.contentDuplicates"
      @cancel="onConflictCancel"
      @confirm="onConflictConfirm"
    />

    <!-- 新建目录 -->
    <Modal v-if="mkdir.open" title="新建目录" @close="mkdir.open = false">
      <input v-model="mkdir.name" class="input" placeholder="目录名" autofocus @keyup.enter="doMkdir" />
      <template #footer>
        <button class="btn" @click="mkdir.open = false">取消</button>
        <button class="btn btn--primary" :disabled="mkdir.busy || !mkdir.name.trim()" @click="doMkdir">创建</button>
      </template>
    </Modal>

    <!-- 重命名 -->
    <Modal v-if="rename.open" title="重命名" @close="rename.open = false">
      <input v-model="rename.name" class="input" autofocus @keyup.enter="doRename" />
      <template #footer>
        <button class="btn" @click="rename.open = false">取消</button>
        <button class="btn btn--primary" :disabled="rename.busy || !rename.name.trim()" @click="doRename">确定</button>
      </template>
    </Modal>

    <!-- 移动（单条 / 批量） -->
    <Modal v-if="move.open" :title="move.entries.length > 1 ? `移动 ${move.entries.length} 项到` : '移动到'" @close="move.open = false">
      <div class="movebox">
        <div class="movebox__where mono">
          <button class="movebox__crumb" @click="move.target = ''; loadMoveDirs()">根目录</button>
          <template v-for="(seg, i) in move.target ? move.target.split('/') : []" :key="i">
            <span>/</span>
            <button class="movebox__crumb" @click="move.target = (move.target.split('/').slice(0, i + 1).join('/')); loadMoveDirs()">{{ seg }}</button>
          </template>
        </div>
        <ul class="movebox__dirs">
          <li v-for="d in move.dirs" :key="d.name">
            <button class="movebox__dir" @click="move.target = joinPath(move.target, d.name); loadMoveDirs()">
              <Icon name="folder" /> {{ d.name }}
            </button>
          </li>
          <li v-if="!move.dirs.length" class="muted movebox__none">这一层没有子目录</li>
        </ul>
      </div>
      <template #footer>
        <button class="btn" @click="move.open = false">取消</button>
        <button class="btn btn--primary" :disabled="move.busy" @click="doMove">
          移到 {{ move.target ? `/${move.target}` : '根目录' }}
        </button>
      </template>
    </Modal>

    <!-- 删除确认（单条 / 批量） -->
    <Modal v-if="del.open" title="删除" @close="del.open = false">
      <p v-if="del.entries.length === 1" class="del__text">
        确定删除{{ del.entries[0]?.is_dir ? '目录' : '文件' }}
        <strong>{{ del.entries[0]?.name }}</strong> 吗?
        <template v-if="del.entries[0]?.is_dir">目录里的内容会一起删除, </template>
        其他空间里对它的分享不受影响。
      </p>
      <p v-else class="del__text">
        确定删除选中的 <strong>{{ del.entries.length }} 项</strong> 吗?（目录会连同内容一起删除，其他空间里的分享不受影响。）
      </p>
      <template #footer>
        <button class="btn" @click="del.open = false">取消</button>
        <button class="btn btn--primary" :disabled="del.busy" @click="doDelete">删除</button>
      </template>
    </Modal>

    <!-- 分享到图床（单图 / 整目录 / 多选批量） -->
    <Modal
      v-if="shareImg.open"
      :title="shareImg.mode === 'dir' ? '整目录分享到图床' : shareImg.mode === 'batch' ? `批量分享 ${shareImg.entries.length} 项到图床` : '分享到图床'"
      @close="shareImg.open = false"
    >
      <template v-if="!shareImg.singleResult && !shareImg.batchResult">
        <p class="muted share__desc">
          <template v-if="shareImg.mode === 'dir'">
            把目录「<strong>{{ shareImg.entries[0]?.name }}</strong>」中的图片挂到公开图床相册（零拷贝 hardlink，不复制文件）。
          </template>
          <template v-else-if="shareImg.mode === 'batch'">
            把选中的 <strong>{{ shareImg.entries.length }} 项</strong> 中的图片批量挂到公开图床相册（非图片文件会自动跳过）。
          </template>
          <template v-else>
            把「{{ shareImg.entries[0]?.name }}」挂到公开相册（不复制文件，只加一条指向）。
          </template>
        </p>

        <div class="share__modes">
          <label class="share__mode">
            <input v-model="shareImg.targetType" type="radio" value="existing" />
            <span>选择已有相册</span>
          </label>
          <label class="share__mode">
            <input v-model="shareImg.targetType" type="radio" value="new" />
            <span>新建 / 复用指定名称相册</span>
          </label>
        </div>

        <label v-if="shareImg.targetType === 'existing'" class="share__field mono">
          目标相册
          <select v-model="shareImg.albumId" class="input">
            <option value="">默认相册</option>
            <option v-for="a in shareImg.albums.filter((x) => !x.is_default)" :key="a.id" :value="a.id">{{ a.name }}</option>
          </select>
        </label>
        <label v-else class="share__field mono">
          相册名称（已存在同名相册则直接加入）
          <input v-model="shareImg.albumName" class="input" placeholder="例如：旅行相册" @keyup.enter="doShareImages" />
        </label>

        <div v-if="shareImg.mode !== 'single'" class="share__opts">
          <label class="files__instant">
            <input v-model="shareImg.recursive" type="checkbox" />
            <span>包含子目录里的图片</span>
          </label>
          <label class="files__instant">
            <input v-model="shareImg.skipDuplicateName" type="checkbox" />
            <span>跳过相册中已有同名图片</span>
          </label>
        </div>
      </template>

      <template v-else-if="shareImg.singleResult">
        <p class="share__desc">公开地址:</p>
        <div class="share__result">
          <input class="input mono" :value="shareImg.singleResult.url" readonly @focus="$event.target.select()" />
          <button class="btn btn--small" @click="copyText(absoluteUrl(shareImg.singleResult.url))">复制</button>
        </div>
      </template>

      <template v-else-if="shareImg.batchResult">
        <div class="share__summary">
          <p class="share__desc">
            目标相册：<strong>{{ shareImg.batchResult.album.name }}</strong>
            <span class="mono muted">（{{ shareImg.batchResult.album_created ? '已新建' : '已加入' }} · 当前共 {{ shareImg.batchResult.album.image_count }} 张）</span>
          </p>
          <ul class="share__stats mono">
            <li>新分享成功：<strong>{{ shareImg.batchResult.shared }}</strong> 张</li>
            <li v-if="shareImg.batchResult.deduped">相册内已存在同内容（去重）：{{ shareImg.batchResult.deduped }} 张</li>
            <li v-if="shareImg.batchResult.skipped_non_images">跳过非图片文件：{{ shareImg.batchResult.skipped_non_images }} 个</li>
            <li v-if="shareImg.batchResult.skipped_duplicate_names.length" class="share__warn">
              跳过同名文件（{{ shareImg.batchResult.skipped_duplicate_names.length }}）：{{ shareImg.batchResult.skipped_duplicate_names.slice(0, 8).join('、') }}{{ shareImg.batchResult.skipped_duplicate_names.length > 8 ? '…' : '' }}
            </li>
            <li v-if="shareImg.batchResult.skipped_too_large.length" class="share__warn">
              超过图床单图上限（{{ shareImg.batchResult.skipped_too_large.length }}）：{{ shareImg.batchResult.skipped_too_large.slice(0, 6).join('、') }}{{ shareImg.batchResult.skipped_too_large.length > 6 ? '…' : '' }}
            </li>
          </ul>
        </div>
      </template>

      <template #footer>
        <button class="btn" @click="shareImg.open = false">关闭</button>
        <button v-if="shareImg.batchResult" class="btn btn--primary" @click="shareImg.open = false; router.push('/photos')">
          前往图床查看
        </button>
        <button
          v-else-if="!shareImg.singleResult"
          class="btn btn--primary"
          :disabled="shareImg.busy || (shareImg.targetType === 'new' && !shareImg.albumName.trim())"
          @click="doShareImages"
        >
          {{ shareImg.busy ? '分享中…' : '开始分享' }}
        </button>
      </template>
    </Modal>

    <!-- 分享到访客（支持绑定已有密钥 / 新建命名密钥 / 独立直链） -->
    <Modal v-if="shareGuest.open" title="分享到访客空间" @close="shareGuest.open = false">
      <template v-if="!shareGuest.result">
        <p class="muted share__desc">把「<strong>{{ shareGuest.entry?.name }}</strong>」挂到访客空间：仅免密直链只有管理员列表可见并可分享 URL；绑定密钥后，访客输入 8 位短码也可在列表查看并下载。</p>
        <div class="share__modes">
          <label class="share__mode">
            <input v-model="shareGuest.mode" type="radio" value="none" />
            <span>仅免密直链 (24h)</span>
          </label>
          <label class="share__mode">
            <input v-model="shareGuest.mode" type="radio" value="existing" :disabled="!shareGuest.keys.length" />
            <span>绑定已有密钥{{ shareGuest.keys.length ? '' : '（无有效密钥）' }}</span>
          </label>
          <label class="share__mode">
            <input v-model="shareGuest.mode" type="radio" value="new" />
            <span>新建命名密钥并绑定</span>
          </label>
        </div>

        <label v-if="shareGuest.mode === 'existing'" class="share__field mono">
          选择有效密钥
          <select v-model="shareGuest.keyId" class="input">
            <option v-for="k in shareGuest.keys" :key="k.id" :value="k.id">
              {{ k.note ? `${k.note} · ` : '' }}{{ groupGuestCode(k.code) }}
            </option>
          </select>
        </label>

        <div v-else-if="shareGuest.mode === 'new'" class="share__opts">
          <label class="share__field mono">
            密钥名称
            <input v-model="shareGuest.newKeyNote" class="input" placeholder="例如：给朋友的活动照片" maxlength="50" />
          </label>
          <label class="share__field mono">
            有效期
            <select v-model="shareGuest.newKeyTtl" class="input">
              <option value="30m">30 分钟</option>
              <option value="1h">1 小时</option>
              <option value="24h">24 小时</option>
            </select>
          </label>
        </div>
      </template>
      <template v-else>
        <LinkCard :url="shareGuest.result.url" :expires-at="shareGuest.result.expires_at" :name="shareGuest.result.orig_name" />
        <div v-if="shareGuest.result.key_code" class="share__keybox mono">
          <span>
            已绑定密钥：<strong>{{ shareGuest.result.key_note ? `${shareGuest.result.key_note} · ` : '' }}{{ groupGuestCode(shareGuest.result.key_code) }}</strong>
          </span>
          <button class="btn btn--small" @click="copyText(groupGuestCode(shareGuest.result.key_code))">复制密钥</button>
        </div>
      </template>
      <template #footer>
        <button class="btn" @click="shareGuest.open = false">关闭</button>
        <button v-if="!shareGuest.result" class="btn btn--primary" :disabled="shareGuest.busy" @click="doShareGuest">
          {{ shareGuest.busy ? '分享中…' : '确认分享' }}
        </button>
        <button v-else class="btn btn--primary" @click="shareGuest.open = false; router.push('/guest')">
          去访客空间查看
        </button>
      </template>
    </Modal>

    <!-- 预览 -->
    <Modal v-if="preview.open" :title="preview.entry?.name || '预览'" wide @close="preview.open = false">
      <div class="previewbox">
        <img v-if="preview.kind === 'image'" :src="previewUrl(preview.entry)" :alt="preview.entry?.name" class="previewbox__img" />
        <video v-else-if="preview.kind === 'video'" :src="previewUrl(preview.entry)" controls class="previewbox__video"></video>
        <pre v-else class="previewbox__text">{{ preview.loading ? '加载中…' : preview.text }}</pre>
      </div>
      <template #footer>
        <a class="btn" :href="downloadUrl(preview.entry)" download>下载</a>
        <button class="btn btn--primary" @click="preview.open = false">关闭</button>
      </template>
    </Modal>
  </div>
</template>

<style scoped>
.files__top {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 16px;
  flex-wrap: wrap;
  margin-bottom: 18px;
}

.crumbs {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 2px;
  font-size: 15px;
}

.crumbs__item {
  padding: 2px 4px;
  border: 0;
  background: none;
  color: var(--muted);
  cursor: pointer;
  transition: color .2s var(--ease-out);
}

.crumbs__item:hover {
  color: var(--red);
}

.crumbs__item--here {
  color: var(--ink);
  font-weight: 700;
}

.crumbs__sep {
  color: var(--soft);
}

.files__quota {
  display: flex;
  align-items: center;
  gap: 10px;
  color: var(--muted);
  white-space: nowrap;
}

.files__quota-rail {
  width: 110px;
}

.files__bar {
  display: flex;
  align-items: center;
  gap: 10px;
  flex-wrap: wrap;
  margin-bottom: 14px;
}

.files__instant {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: 13px;
  color: var(--muted);
  cursor: pointer;
  user-select: none;
}

.files__instant input {
  accent-color: var(--red);
}

.files__hint {
  font-size: 12px;
  margin-left: auto;
}

.viewswitch {
  display: inline-flex;
  border: 1px solid var(--soft);
  border-radius: 6px;
  overflow: hidden;
  background: var(--paper-raised);
}

.viewswitch__btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  padding: 6px 9px;
  border: 0;
  background: transparent;
  color: var(--muted);
  cursor: pointer;
}

.viewswitch__btn--on {
  background: var(--ink);
  color: var(--paper);
}

.files__loading {
  border-radius: 0;
}

.entry__thumb {
  width: 26px;
  height: 26px;
  border-radius: 4px;
  object-fit: cover;
  flex: none;
  background: var(--softer);
}

.files__grid {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(172px, 1fr));
  gap: 12px;
  padding: 14px;
}

.fcard {
  overflow: hidden;
  border-radius: 8px;
  display: flex;
  flex-direction: column;
  transition: border-color .2s, box-shadow .2s;
}

.fcard--selected {
  border-color: var(--red);
  box-shadow: 0 0 0 1px var(--red);
}

.fcard__cover {
  position: relative;
  aspect-ratio: 4 / 3;
  background: var(--paper);
  display: flex;
  align-items: center;
  justify-content: center;
  cursor: pointer;
  overflow: hidden;
}

.fcard__cover img {
  width: 100%;
  height: 100%;
  object-fit: cover;
}

.fcard__icon {
  color: var(--muted);
}

.fcard__chk {
  position: absolute;
  top: 7px;
  left: 7px;
  background: rgba(250, 247, 240, .88);
  padding: 3px;
  border-radius: 4px;
  display: inline-flex;
}

.fcard__chk input {
  width: 15px;
  height: 15px;
  accent-color: var(--red);
  cursor: pointer;
}

.fcard__body {
  padding: 9px 10px;
  display: flex;
  flex-direction: column;
  gap: 4px;
}

.fcard__name {
  padding: 0;
  border: 0;
  background: none;
  text-align: left;
  font-size: 13px;
  font-weight: 600;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  cursor: pointer;
}

.fcard__name:hover {
  color: var(--red);
}

.fcard__ops {
  display: flex;
  flex-wrap: wrap;
  gap: 2px;
  margin-top: 2px;
}

.share__keybox {
  margin-top: 12px;
  padding: 10px 12px;
  background: var(--paper);
  border: 1px solid var(--soft);
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  flex-wrap: wrap;
}

.precheck {
  margin-bottom: 14px;
  padding: 10px 14px;
  border-left: 3px solid var(--blue);
  color: var(--ink);
}

.batchbar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  flex-wrap: wrap;
  margin-bottom: 14px;
  padding: 9px 14px;
  border-left: 3px solid var(--red);
}

.batchbar__count {
  color: var(--ink);
  font-weight: 700;
}

.batchbar__ops {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
}

.uploads {
  margin-bottom: 14px;
  padding: 6px 14px;
}

.uploads__head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 6px 0 8px;
  border-bottom: 1px solid var(--soft);
  color: var(--muted);
}

.uploads__body {
  max-height: 220px;
  overflow-y: auto;
}

.uploads__row {
  display: grid;
  grid-template-columns: minmax(120px, 1fr) auto minmax(90px, 180px) auto;
  align-items: center;
  gap: 12px;
  padding: 7px 0;
  border-bottom: 1px solid var(--softer);
  font-size: 13px;
}

.uploads__row:last-child {
  border-bottom: 0;
}

.uploads__name {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.uploads__phase {
  color: var(--muted);
  white-space: nowrap;
}

.uploads__fill--error {
  background: var(--muted);
}

.files__list {
  min-height: 200px;
  transition: border-color .2s, box-shadow .2s;
}

.files__list--drag {
  border-color: var(--red);
  box-shadow: inset 0 0 0 1px var(--red);
}

.files__chk {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  cursor: pointer;
}

.files__chk input {
  width: 15px;
  height: 15px;
  accent-color: var(--red);
  cursor: pointer;
}

.files__head {
  display: grid;
  grid-template-columns: 24px minmax(0, 1fr) 90px 130px max-content;
  gap: 12px;
  align-items: center;
  padding: 10px 16px;
  border-bottom: 1px solid var(--ink);
  color: var(--muted);
  text-transform: uppercase;
  letter-spacing: .08em;
}

.entry {
  display: grid;
  grid-template-columns: 24px minmax(0, 1fr) 90px 130px max-content;
  gap: 12px;
  align-items: center;
  padding: 4px 16px;
  border-bottom: 1px solid var(--softer);
  transition: background .15s;
}

.entry:last-child {
  border-bottom: 0;
}

.entry:hover {
  background: rgba(24, 23, 18, .03);
}

.entry--selected {
  background: rgba(228, 60, 74, .06);
}

.entry__name {
  display: flex;
  align-items: center;
  gap: 9px;
  min-width: 0;
  padding: 6px 0;
  border: 0;
  background: none;
  text-align: left;
  font-size: 14px;
  cursor: pointer;
}

.entry__name span {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.entry__name:hover span {
  color: var(--red);
}

.entry__icon {
  flex: none;
  color: var(--muted);
}

.entry__icon--dir {
  color: var(--ink);
}

.files__col-size,
.files__col-time {
  color: var(--muted);
  white-space: nowrap;
}

.files__col-ops {
  display: flex;
  gap: 2px;
  justify-self: end;
  white-space: nowrap;
}

.files__empty {
  padding: 48px 16px;
  text-align: center;
  color: var(--muted);
  font-size: 14px;
}

.movebox__where {
  display: flex;
  align-items: center;
  gap: 4px;
  flex-wrap: wrap;
  color: var(--muted);
  margin-bottom: 10px;
}

.movebox__crumb {
  padding: 2px 4px;
  border: 0;
  background: none;
  color: var(--ink);
  font: inherit;
  cursor: pointer;
}

.movebox__crumb:hover {
  color: var(--red);
}

.movebox__dirs {
  max-height: 240px;
  overflow-y: auto;
  border: 1px solid var(--softer);
}

.movebox__dir {
  display: flex;
  align-items: center;
  gap: 8px;
  width: 100%;
  padding: 8px 12px;
  border: 0;
  border-bottom: 1px solid var(--softer);
  background: none;
  text-align: left;
  font-size: 14px;
  cursor: pointer;
}

.movebox__dir:hover {
  background: rgba(24, 23, 18, .04);
  color: var(--red);
}

.movebox__none {
  padding: 20px;
  text-align: center;
  font-size: 13px;
}

.del__text {
  font-size: 14px;
  line-height: 1.7;
}

.del__text strong {
  color: var(--red);
}

.share__desc {
  font-size: 14px;
  line-height: 1.7;
  margin-bottom: 12px;
}

.share__modes {
  display: flex;
  gap: 16px;
  flex-wrap: wrap;
  margin-bottom: 12px;
}

.share__mode {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: 13px;
  cursor: pointer;
}

.share__mode input {
  accent-color: var(--red);
}

.share__field {
  display: flex;
  flex-direction: column;
  gap: 6px;
  color: var(--muted);
  text-transform: uppercase;
  letter-spacing: .08em;
}

.share__opts {
  display: flex;
  flex-direction: column;
  gap: 8px;
  margin-top: 12px;
}

.share__result {
  display: flex;
  gap: 8px;
}

.share__result .input {
  font-size: 12px;
}

.share__stats {
  display: flex;
  flex-direction: column;
  gap: 6px;
  padding: 10px 12px;
  background: var(--paper);
  border: 1px solid var(--softer);
  line-height: 1.6;
}

.share__warn {
  color: var(--red);
}

.previewbox {
  display: flex;
  justify-content: center;
}

.previewbox__img {
  max-height: 56vh;
  max-width: 100%;
  object-fit: contain;
}

.previewbox__video {
  max-height: 56vh;
  max-width: 100%;
  background: #11100f;
}

.previewbox__text {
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
  .files__hint {
    display: none;
  }

  .files__head {
    grid-template-columns: 24px 1fr;
    padding: 8px 12px;
  }

  .files__head .files__col-size,
  .files__head .files__col-time,
  .files__head .files__col-ops {
    display: none;
  }

  .entry {
    grid-template-columns: 24px minmax(0, 1fr) auto;
    grid-template-areas:
      "chk name size"
      "ops ops ops";
    gap: 4px 10px;
    padding: 8px 12px;
  }

  .entry > .files__chk {
    grid-area: chk;
  }

  .entry > .entry__name {
    grid-area: name;
    padding: 2px 0;
  }

  .entry > .files__col-size {
    grid-area: size;
    display: block;
    font-size: 11px;
  }

  .entry > .files__col-time {
    display: none;
  }

  .entry > .files__col-ops {
    grid-area: ops;
    justify-self: start;
    flex-wrap: wrap;
    padding-left: 30px;
    gap: 4px;
  }

  .uploads__row {
    grid-template-columns: minmax(0, 1fr) auto;
    gap: 6px 10px;
  }

  .uploads__rail {
    grid-column: 1 / -1;
  }
}
</style>
