<script setup>
import { computed, onBeforeUnmount, onMounted, reactive, ref, watch } from 'vue'
import { api } from '../api'
import { xhrUpload } from '../upload'
import { hashFile } from '../hash'
import {
  extractFromInput,
  extractFromDrop,
  makeUniqueName,
  checkBlobsInBatches,
  formatExistingLocations,
} from '../folder'
import { auth, toast, absoluteUrl, copyText, syncRev } from '../store'
import { fmtBytes, fmtTime, isImageName } from '../format'
import Icon from '../components/Icon.vue'
import Modal from '../components/Modal.vue'
import ConflictModal from '../components/ConflictModal.vue'

const MAX_IMAGE_BYTES = 20 * 1024 * 1024
const PER_PAGE = 50
const ROW_H = 190

const SORT_OPTIONS = [
  { value: 'newest', label: '最新上传' },
  { value: 'oldest', label: '最早上传' },
  { value: 'taken', label: '拍摄时间' },
  { value: 'title', label: '标题 A-Z' },
  { value: 'size', label: '文件大小' },
]

const ORIENTATION_OPTIONS = [
  { value: '', label: '全部构图' },
  { value: 'landscape', label: '横图' },
  { value: 'portrait', label: '竖图' },
  { value: 'square', label: '方图' },
]

const ORIENTATION_LABELS = {
  landscape: '横图',
  portrait: '竖图',
  square: '方图',
}

// ---------- 视图与筛选状态 ----------
const topMode = ref('albums') // 'albums' | 'timeline'
const activeAlbum = ref(null) // null = 顶层(相册墙或时间线); 对象 = 进入某相册
const albums = ref([])
const tags = ref([])
const months = ref([])
const images = ref([])
const total = ref(0)
const page = ref(0)
const loadingAlbums = ref(false)
const loading = ref(false)
const wallError = ref('')
const dragDepth = ref(0)
const dragging = computed(() => dragDepth.value > 0)
const albumViewMode = ref(localStorage.getItem('yukipan_album_view') || 'card') // 'card' | 'list'
const wallViewMode = ref(localStorage.getItem('yukipan_wall_view') || 'grid') // 'grid' | 'list'
let wallReqSeq = 0

const filters = reactive({
  q: '',
  tags: [], // AND 交集
  favorite: false,
  orientation: '', // '' | 'landscape' | 'portrait' | 'square'
  month: '', // '' | 'YYYY-MM'
  sort: 'newest',
  panelOpen: false,
  tagSearch: '',
})

const searchInput = ref('')
let searchTimer = null

watch(searchInput, (val) => {
  if (searchTimer) clearTimeout(searchTimer)
  searchTimer = setTimeout(() => {
    const trimmed = val.trim()
    if (filters.q !== trimmed) {
      filters.q = trimmed
      if (showWall.value) resetWall()
    }
  }, 250)
})

function setAlbumViewMode(m) {
  albumViewMode.value = m
  localStorage.setItem('yukipan_album_view', m)
}

function setWallViewMode(m) {
  wallViewMode.value = m
  localStorage.setItem('yukipan_wall_view', m)
}

const activeFilterCount = computed(() => {
  let n = 0
  if (filters.favorite) n++
  if (filters.orientation) n++
  if (filters.month) n++
  n += filters.tags.length
  return n
})

const hasActiveFilter = computed(() => Boolean(filters.q) || activeFilterCount.value > 0)

const showWall = computed(
  () => Boolean(activeAlbum.value || topMode.value === 'timeline' || hasActiveFilter.value),
)

const filteredTagPool = computed(() => {
  const kw = filters.tagSearch.trim().toLowerCase()
  const list = kw
    ? tags.value.filter((t) => t.name.toLowerCase().includes(kw))
    : tags.value
  return list.slice(0, 48)
})

const ratios = reactive({})

function displayName(img) {
  if (!img) return ''
  return (img.title && img.title.trim()) || img.orig_name
}

function displayDate(img) {
  return img.taken_at || img.created_at
}

function monthKeyOf(iso) {
  const d = new Date(iso)
  if (Number.isNaN(d.getTime())) return '未知日期'
  const y = d.getFullYear()
  const m = String(d.getMonth() + 1).padStart(2, '0')
  return `${y}年${m}月`
}

const showTimelineGroups = computed(
  () =>
    topMode.value === 'timeline' &&
    !activeAlbum.value &&
    ['taken', 'newest', 'oldest'].includes(filters.sort),
)

const groupedImages = computed(() => {
  if (!showTimelineGroups.value) {
    return [{ key: 'all', label: '', items: images.value.map((img, index) => ({ img, index })) }]
  }
  const map = new Map()
  images.value.forEach((img, index) => {
    const iso = filters.sort === 'taken' ? displayDate(img) : img.created_at
    const label = monthKeyOf(iso)
    if (!map.has(label)) map.set(label, [])
    map.get(label).push({ img, index })
  })
  return Array.from(map.entries()).map(([label, items]) => ({ key: label, label, items }))
})

function switchTopMode(mode) {
  if (topMode.value === mode && !activeAlbum.value) return
  activeAlbum.value = null
  topMode.value = mode
  clearSelection()
  if (mode === 'timeline') {
    if (filters.sort === 'newest' && !hasActiveFilter.value) {
      filters.sort = 'taken'
    }
    loadMonths()
    resetWall()
  } else {
    loadAlbums()
    loadMonths()
    if (hasActiveFilter.value) resetWall()
  }
}

function toggleFilterTag(name) {
  const idx = filters.tags.indexOf(name)
  if (idx >= 0) filters.tags.splice(idx, 1)
  else filters.tags.push(name)
  if (showWall.value) resetWall()
}

function toggleFavoriteFilter() {
  filters.favorite = !filters.favorite
  if (showWall.value) resetWall()
}

function setOrientationFilter(val) {
  filters.orientation = filters.orientation === val ? '' : val
  if (showWall.value) resetWall()
}

function setMonthFilter(val) {
  filters.month = filters.month === val ? '' : val
  if (showWall.value) resetWall()
}

function onSortChange() {
  if (showWall.value) resetWall()
}

function clearSearch() {
  searchInput.value = ''
  if (searchTimer) clearTimeout(searchTimer)
  if (filters.q) {
    filters.q = ''
    if (showWall.value) resetWall()
  }
}

function clearAllFilters() {
  searchInput.value = ''
  if (searchTimer) clearTimeout(searchTimer)
  filters.q = ''
  filters.tags.splice(0)
  filters.favorite = false
  filters.orientation = ''
  filters.month = ''
  if (showWall.value) resetWall()
}

// ---------- 数据拉取 ----------
async function loadAlbums(silent = false) {
  if (!silent) loadingAlbums.value = true
  try {
    albums.value = await api.get('/api/albums')
    if (activeAlbum.value) {
      const fresh = albums.value.find((a) => a.id === activeAlbum.value.id)
      if (fresh) activeAlbum.value = fresh
    }
  } catch (e) {
    if (!silent) toast(e.message, 'error')
  } finally {
    if (!silent) loadingAlbums.value = false
  }
}

async function loadTags() {
  try {
    tags.value = await api.get('/api/tags')
  } catch {
    tags.value = []
  }
}

async function loadMonths() {
  try {
    months.value = await api.get('/api/images/months', {
      album_id: activeAlbum.value?.id || undefined,
    })
  } catch {
    months.value = []
  }
}

function buildListParams(targetPage) {
  return {
    album_id: activeAlbum.value?.id || undefined,
    q: filters.q || undefined,
    tags: filters.tags.length ? filters.tags.join(',') : undefined,
    favorite: filters.favorite ? 'true' : undefined,
    orientation: filters.orientation || undefined,
    month: filters.month || undefined,
    sort: filters.sort || undefined,
    page: targetPage,
    per_page: PER_PAGE,
  }
}

async function loadMore(forceSeq, { silent = false, replace = false } = {}) {
  if (forceSeq === undefined && loading.value) return
  const seq = forceSeq ?? ++wallReqSeq
  if (!silent) loading.value = true
  if (!silent) wallError.value = ''
  try {
    const targetPage = replace ? 1 : page.value + 1
    const data = await api.get('/api/images/list', buildListParams(targetPage))
    if (seq !== wallReqSeq) return
    if (replace) {
      images.value = data.items
    } else {
      images.value.push(...data.items)
    }
    total.value = data.total
    page.value = data.page
  } catch (e) {
    if (seq !== wallReqSeq) return
    if (!silent) wallError.value = e.message
  } finally {
    if (seq === wallReqSeq && !silent) loading.value = false
  }
}

function resetWall(silent = false) {
  const seq = ++wallReqSeq
  if (!silent) {
    images.value = []
    page.value = 0
    total.value = 0
  }
  loadMore(seq, { silent, replace: true })
}

function openAlbum(a) {
  activeAlbum.value = a
  clearSelection()
  loadMonths()
  resetWall()
}

function backToAlbums() {
  activeAlbum.value = null
  lightbox.open = false
  clearSelection()
  loadAlbums()
  loadMonths()
  if (topMode.value === 'timeline' || hasActiveFilter.value) {
    resetWall()
  }
}

onMounted(() => {
  loadAlbums()
  loadTags()
  loadMonths()
})

// SSE 多端实时同步：其他设备改图床时静默刷新
watch(
  () => syncRev.photos,
  () => {
    loadAlbums(true)
    loadTags()
    loadMonths()
    if (showWall.value && !admin.busy) {
      resetWall(true)
    }
  },
)

function onImgLoad(id, e) {
  const img = e.target
  if (img.naturalWidth && img.naturalHeight) ratios[id] = img.naturalWidth / img.naturalHeight
}

function onImgFallback(e, url) {
  if (e.target.dataset.fbk) return
  e.target.dataset.fbk = '1'
  e.target.src = url
}

function cellStyle(img) {
  const r =
    img.width && img.height
      ? Math.min(3, Math.max(0.45, img.width / img.height))
      : ratios[img.id] || 1.5
  return { flexGrow: Math.round(r * ROW_H), flexBasis: `${Math.round(r * ROW_H)}px` }
}

// ---------- 多选与批量编辑 ----------
const selectMode = ref(false)
const selectedIds = reactive(new Set())
const selectedCount = computed(() => selectedIds.size)

function toggleSelectMode() {
  selectMode.value = !selectMode.value
  if (!selectMode.value) selectedIds.clear()
}

function clearSelection() {
  selectedIds.clear()
  selectMode.value = false
}

function toggleSelectImage(id) {
  if (!selectMode.value) selectMode.value = true
  if (selectedIds.has(id)) selectedIds.delete(id)
  else selectedIds.add(id)
}

function selectAllLoaded() {
  if (selectedIds.size === images.value.length) {
    selectedIds.clear()
  } else {
    images.value.forEach((img) => selectedIds.add(img.id))
  }
}

const batch = reactive({
  open: false,
  busy: false,
  albumId: '', // '' 表示不更改
  favoriteMode: 'keep', // 'keep' | 'yes' | 'no'
  addTags: '',
  titlePrefix: '',
  deleteConfirm: false,
})

function openBatchModal() {
  if (!selectedIds.size) return
  batch.albumId = ''
  batch.favoriteMode = 'keep'
  batch.addTags = ''
  batch.titlePrefix = ''
  batch.open = true
}

async function doBatchFavorite(flag) {
  if (!selectedIds.size || batch.busy) return
  batch.busy = true
  try {
    const ids = Array.from(selectedIds)
    await api.post('/api/images/batch-meta', { ids, is_favorite: flag })
    images.value.forEach((img) => {
      if (selectedIds.has(img.id)) img.is_favorite = flag
    })
    toast(flag ? `已为 ${ids.length} 张图片添加星标` : `已取消 ${ids.length} 张图片星标`)
    clearSelection()
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    batch.busy = false
  }
}

async function doBatchMeta() {
  if (!selectedIds.size || batch.busy) return
  const payload = { ids: Array.from(selectedIds) }
  if (batch.albumId) payload.album_id = batch.albumId
  if (batch.favoriteMode === 'yes') payload.is_favorite = true
  else if (batch.favoriteMode === 'no') payload.is_favorite = false
  const addTags = batch.addTags.split(/[,，]/).map((s) => s.trim()).filter(Boolean)
  if (addTags.length) payload.add_tags = addTags
  if (batch.titlePrefix.trim()) payload.title_prefix = batch.titlePrefix
  if (
    !payload.album_id &&
    payload.is_favorite === undefined &&
    !payload.add_tags &&
    !payload.title_prefix
  ) {
    toast('请至少填写一项要批量修改的属性', 'error')
    return
  }
  batch.busy = true
  try {
    const res = await api.post('/api/images/batch-meta', payload)
    toast(`已批量更新 ${res.updated} 张图片`)
    batch.open = false
    clearSelection()
    loadAlbums(true)
    loadTags()
    resetWall(true)
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    batch.busy = false
  }
}

async function doBatchDelete() {
  if (!selectedIds.size || batch.busy) return
  batch.busy = true
  let ok = 0
  let failed = 0
  for (const id of Array.from(selectedIds)) {
    try {
      await api.post('/api/images/delete', { id })
      ok++
    } catch {
      failed++
    }
  }
  batch.busy = false
  batch.deleteConfirm = false
  clearSelection()
  toast(failed ? `已拿掉 ${ok} 张，失败 ${failed} 张` : `已从图床拿掉 ${ok} 张`, failed ? 'error' : 'info')
  loadAlbums(true)
  loadTags()
  loadMonths()
  resetWall(true)
}

async function quickToggleFavorite(img) {
  if (!auth.user) return
  const next = !img.is_favorite
  img.is_favorite = next
  try {
    await api.post('/api/images/meta', { id: img.id, is_favorite: next })
    if (filters.favorite && !next) resetWall(true)
  } catch (e) {
    img.is_favorite = !next
    toast(e.message, 'error')
  }
}

// ---------- 灯箱与详情/编辑抽屉 ----------
const lightbox = reactive({ open: false, index: 0, infoOpen: false })
const current = computed(() => images.value[lightbox.index] || null)

const editMeta = reactive({
  title: '',
  description: '',
  takenLocal: '',
  clearTaken: false,
  isFavorite: false,
  albumId: '',
  tagsText: '',
  saving: false,
})

function isoToDatetimeLocal(iso) {
  if (!iso) return ''
  const d = new Date(iso)
  if (Number.isNaN(d.getTime())) return ''
  const pad = (n) => String(n).padStart(2, '0')
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`
}

function syncEditForm(img) {
  if (!img) return
  editMeta.title = img.title || ''
  editMeta.description = img.description || ''
  editMeta.takenLocal = isoToDatetimeLocal(img.taken_at)
  editMeta.clearTaken = false
  editMeta.isFavorite = Boolean(img.is_favorite)
  editMeta.albumId = img.album_id || ''
  editMeta.tagsText = (img.tags || []).join(', ')
}

watch(current, (img) => {
  if (img && lightbox.infoOpen) syncEditForm(img)
})

function openLightbox(i) {
  lightbox.index = i
  lightbox.open = true
  if (lightbox.infoOpen && images.value[i]) {
    syncEditForm(images.value[i])
  }
}

function toggleInfoDrawer() {
  lightbox.infoOpen = !lightbox.infoOpen
  if (lightbox.infoOpen && current.value) {
    syncEditForm(current.value)
  }
}

function copyMarkdown(img) {
  const title = displayName(img).replace(/[[\]]/g, '')
  copyText(`![${title}](${absoluteUrl(img.url)})`)
}

async function saveMetaDrawer() {
  const img = current.value
  if (!img || editMeta.saving) return
  editMeta.saving = true
  try {
    const payload = {
      id: img.id,
      title: editMeta.title.trim(),
      description: editMeta.description.trim(),
      is_favorite: editMeta.isFavorite,
    }
    if (editMeta.albumId && editMeta.albumId !== img.album_id) {
      payload.album_id = editMeta.albumId
    }
    if (editMeta.clearTaken) {
      payload.clear_taken_at = true
    } else if (editMeta.takenLocal) {
      const dt = new Date(editMeta.takenLocal)
      if (!Number.isNaN(dt.getTime())) {
        payload.taken_at = dt.toISOString()
      }
    }

    const updated = await api.post('/api/images/meta', payload)
    const nextTags = editMeta.tagsText.split(/[,，]/).map((s) => s.trim()).filter(Boolean)
    const savedTags = await api.post('/api/images/tags', { id: img.id, tags: nextTags })

    Object.assign(img, updated, { tags: savedTags })
    syncEditForm(img)
    toast('图片信息已保存')
    loadAlbums(true)
    loadTags()
    loadMonths()
    if (activeAlbum.value && payload.album_id && payload.album_id !== activeAlbum.value.id) {
      lightbox.open = false
      resetWall(true)
    }
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    editMeta.saving = false
  }
}

function step(d) {
  const n = images.value.length
  if (!n) return
  lightbox.index = (lightbox.index + d + n) % n
  if (lightbox.index >= n - 3 && images.value.length < total.value) loadMore()
}

function onKey(e) {
  if (!lightbox.open) return
  const tag = e.target?.tagName
  if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return
  if (e.key === 'Escape') lightbox.open = false
  else if (e.key === 'ArrowLeft') step(-1)
  else if (e.key === 'ArrowRight') step(1)
  else if (e.key === 'i' || e.key === 'I') toggleInfoDrawer()
}

onMounted(() => document.addEventListener('keydown', onKey))
onBeforeUnmount(() => document.removeEventListener('keydown', onKey))

// ---------- 管理（上传图片 + 上传文件夹建同名相册 + 预检冲突弹窗） ----------
const admin = reactive({
  uploadOpen: false,
  extracted: null,
  albumMode: 'existing', // 'existing' | 'folder' | 'new'
  albumId: '',
  newAlbumName: '',
  tagsInput: '',
  busy: false,
  statusText: '',
  progress: -1,
  albumOpen: false,
  albumName: '',
  removeConfirm: false,
  targetImage: null,
})
const uploadInput = ref(null)
const folderInput = ref(null)
const quickFolderInput = ref(null)

const precheck = reactive({ active: false, text: '' })
const conflict = reactive({
  open: false,
  totalFiles: 0,
  dirConflicts: [],
  nameConflicts: [],
  contentDuplicates: [],
  pending: null,
})

function openUploadModal() {
  admin.extracted = null
  admin.albumMode = 'existing'
  admin.albumId = activeAlbum.value && !activeAlbum.value.is_default ? activeAlbum.value.id : ''
  admin.newAlbumName = ''
  admin.tagsInput = ''
  admin.statusText = ''
  admin.progress = -1
  admin.uploadOpen = true
}

function onPickUploadFiles(e) {
  const ext = extractFromInput(e.target.files || [])
  e.target.value = ''
  if (!ext.items.length) return
  admin.extracted = ext
  if (admin.albumMode === 'folder') admin.albumMode = 'existing'
}

function onPickUploadFolder(e) {
  const ext = extractFromInput(e.target.files || [])
  e.target.value = ''
  if (!ext.items.length) {
    toast('所选文件夹为空', 'error')
    return
  }
  admin.extracted = ext
  if (!activeAlbum.value && ext.rootFolders.length) {
    admin.albumMode = 'folder'
  }
}

function onQuickFolderPick(e) {
  const ext = extractFromInput(e.target.files || [])
  e.target.value = ''
  if (!ext.items.length) {
    toast('所选文件夹为空', 'error')
    return
  }
  startPhotoPrecheck(ext, {
    albumMode: activeAlbum.value ? 'existing' : 'folder',
    albumId: activeAlbum.value?.id || '',
    newAlbumName: '',
    tags: [],
  })
}

async function onDropPhotos(e) {
  dragDepth.value = 0
  if (!auth.user) return
  try {
    const ext = await extractFromDrop(e.dataTransfer)
    if (!ext.items.length) return
    startPhotoPrecheck(ext, {
      albumMode: !activeAlbum.value && ext.isFolder ? 'folder' : 'existing',
      albumId: activeAlbum.value && !activeAlbum.value.is_default ? activeAlbum.value.id : '',
      newAlbumName: '',
      tags: [],
    })
  } catch (err) {
    toast(err.message || '读取拖入内容失败', 'error')
  }
}

async function fetchAlbumFilenames(albumId) {
  if (!albumId) return new Set()
  try {
    const names = await api.get('/api/albums/filenames', { album_id: albumId })
    return new Set(names)
  } catch {
    try {
      const data = await api.get('/api/images/list', { album_id: albumId, page: 1, per_page: 100 })
      return new Set((data.items || []).map((x) => x.orig_name))
    } catch {
      return new Set()
    }
  }
}

async function submitUploadModal() {
  if (!admin.extracted?.items?.length || admin.busy) return
  if (admin.albumMode === 'new' && !admin.newAlbumName.trim()) {
    toast('请输入新相册名', 'error')
    return
  }
  const tagsList = admin.tagsInput.split(/[,，]/).map((s) => s.trim()).filter(Boolean)
  const opts = {
    albumMode: admin.albumMode,
    albumId: admin.albumId,
    newAlbumName: admin.newAlbumName.trim(),
    tags: tagsList,
  }
  const ext = admin.extracted
  admin.uploadOpen = false
  await startPhotoPrecheck(ext, opts)
}

async function startPhotoPrecheck(extracted, opts) {
  if (precheck.active || admin.busy) return

  let nonImageCount = 0
  const oversized = []
  const validItems = []
  for (const it of extracted.items) {
    if (!isImageName(it.name)) {
      nonImageCount++
      continue
    }
    if (it.file.size > MAX_IMAGE_BYTES) {
      oversized.push(it.name)
      continue
    }
    validItems.push({
      ...it,
      key: `${validItems.length}:${it.relPath}`,
      sha256: '',
    })
  }

  if (nonImageCount > 0 || oversized.length > 0) {
    const notes = []
    if (nonImageCount) notes.push(`跳过 ${nonImageCount} 个非图片文件`)
    if (oversized.length) notes.push(`跳过 ${oversized.length} 张超过 20MB 的图片`)
    toast(notes.join('，'))
  }
  if (!validItems.length) {
    toast('没有可上传的图片（仅支持 jpg/jpeg/png/gif/webp/avif 且 ≤ 20MB）', 'error')
    return
  }

  precheck.active = true
  precheck.text = `正在预检相册与图片 (${validItems.length} 张)…`

  try {
    await loadAlbums(true)
    const albumNameSet = new Set(albums.value.map((a) => a.name))
    const defaultAlbum = albums.value.find((a) => a.is_default) || null

    const dirConflicts = []
    const validFolders = Array.from(new Set(validItems.map((x) => x.rootFolder).filter(Boolean)))

    if (opts.albumMode === 'folder' && validFolders.length) {
      const forbidden = new Set([...albumNameSet, ...validFolders])
      for (const folderName of validFolders) {
        if (albumNameSet.has(folderName)) {
          dirConflicts.push({
            original: folderName,
            existingNames: new Set(forbidden),
          })
        }
      }
    } else if (opts.albumMode === 'new' && opts.newAlbumName) {
      if (albumNameSet.has(opts.newAlbumName)) {
        dirConflicts.push({
          original: opts.newAlbumName,
          existingNames: new Set(albumNameSet),
        })
      }
    }

    const nameConflicts = []
    const nameConflictKeys = new Set()
    const existingByGroup = new Map()
    const previewByGroup = new Map()

    const resolvedExistingAlbumId =
      opts.albumMode === 'existing' ? (opts.albumId || defaultAlbum?.id || '') : ''

    for (const item of validItems) {
      const groupKey =
        opts.albumMode === 'folder' && item.rootFolder
          ? `folder:${item.rootFolder}`
          : opts.albumMode === 'new'
            ? `new:${opts.newAlbumName}`
            : `album:${resolvedExistingAlbumId}`

      if (!existingByGroup.has(groupKey)) {
        const set =
          opts.albumMode === 'existing' && resolvedExistingAlbumId
            ? await fetchAlbumFilenames(resolvedExistingAlbumId)
            : new Set()
        existingByGroup.set(groupKey, new Set(set))
        previewByGroup.set(groupKey, new Set(set))
      }

      const previewSet = previewByGroup.get(groupKey)
      if (previewSet.has(item.name)) {
        const renamedPreview = makeUniqueName(item.name, previewSet)
        nameConflictKeys.add(item.key)
        nameConflicts.push({
          key: item.key,
          relPath: item.relPath,
          name: item.name,
          renamedPreview,
        })
      } else {
        previewSet.add(item.name)
      }
    }

    const hashes = []
    for (let i = 0; i < validItems.length; i++) {
      const item = validItems[i]
      precheck.text = `正在计算图片校验和并查重 (${i + 1} / ${validItems.length})…`
      if (item.file.size > 0) {
        item.sha256 = await hashFile(item.file)
        hashes.push(item.sha256)
      }
    }
    const matches = hashes.length ? await checkBlobsInBatches(hashes) : {}
    const contentDuplicates = []
    const contentDupKeys = new Set()
    for (const item of validItems) {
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
      items: validItems,
      opts,
      resolvedExistingAlbumId,
      existingByGroup,
      nameConflictKeys,
      contentDupKeys,
    }

    if (dirConflicts.length || nameConflicts.length || contentDuplicates.length) {
      conflict.totalFiles = validItems.length
      conflict.dirConflicts = dirConflicts
      conflict.nameConflicts = nameConflicts
      conflict.contentDuplicates = contentDuplicates
      conflict.pending = pending
      conflict.open = true
      return
    }

    await executePhotoUpload(pending, {
      dirRenames: {},
      namePolicy: 'rename',
      contentPolicy: 'upload',
    })
  } catch (err) {
    precheck.active = false
    precheck.text = ''
    toast(err.message || '图片预检失败', 'error')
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
  await executePhotoUpload(pending, decision)
}

async function executePhotoUpload(pending, decision) {
  const { items, opts, resolvedExistingAlbumId, existingByGroup, nameConflictKeys, contentDupKeys } = pending
  const workingNames = new Map()
  for (const [k, v] of existingByGroup.entries()) {
    workingNames.set(k, new Set(v))
  }

  const planned = []
  let skippedCount = 0

  for (const item of items) {
    const isNameDup = nameConflictKeys.has(item.key)
    const isContentDup = contentDupKeys.has(item.key)

    if (isContentDup && decision.contentPolicy === 'skip') {
      skippedCount++
      continue
    }
    if (isNameDup && decision.namePolicy === 'skip') {
      skippedCount++
      continue
    }

    let groupKey
    let createAlbumName = ''
    if (opts.albumMode === 'folder' && item.rootFolder) {
      groupKey = `folder:${item.rootFolder}`
      createAlbumName = (decision.dirRenames && decision.dirRenames[item.rootFolder]) || item.rootFolder
    } else if (opts.albumMode === 'new' && opts.newAlbumName) {
      groupKey = `new:${opts.newAlbumName}`
      createAlbumName = (decision.dirRenames && decision.dirRenames[opts.newAlbumName]) || opts.newAlbumName
    } else {
      groupKey = `album:${resolvedExistingAlbumId}`
    }

    if (!workingNames.has(groupKey)) workingNames.set(groupKey, new Set())
    const set = workingNames.get(groupKey)
    let finalName = item.name
    if (set.has(finalName)) {
      finalName = makeUniqueName(finalName, set)
    } else {
      set.add(finalName)
    }

    planned.push({
      ...item,
      createAlbumName,
      finalName,
    })
  }

  if (!planned.length) {
    toast(`已跳过全部 ${skippedCount} 张图片`)
    return
  }

  admin.busy = true
  admin.progress = 0
  admin.statusText = `准备上传 ${planned.length} 张图片…`

  const createdAlbumIds = new Map()
  let uploadedCount = 0
  let instantCount = 0
  let failedCount = 0

  try {
    for (let i = 0; i < planned.length; i++) {
      const item = planned[i]
      let targetAlbumId = opts.albumMode === 'existing' ? opts.albumId : ''

      if (item.createAlbumName) {
        if (!createdAlbumIds.has(item.createAlbumName)) {
          const created = await api.post('/api/albums', { name: item.createAlbumName })
          createdAlbumIds.set(item.createAlbumName, created.id)
        }
        targetAlbumId = createdAlbumIds.get(item.createAlbumName)
      }

      admin.statusText = `正在上传 (${i + 1} / ${planned.length})：${item.finalName}`
      try {
        let done = false
        if (item.sha256) {
          try {
            await api.post('/api/images/instant', {
              name: item.finalName,
              sha256: item.sha256,
              size: item.file.size,
              album_id: targetAlbumId || undefined,
              tags: opts.tags.length ? opts.tags : undefined,
            })
            instantCount++
            uploadedCount++
            done = true
          } catch (e) {
            if (e.status !== 404) throw e
          }
        }
        if (!done) {
          await xhrUpload('/api/images/upload', item.file, {
            filename: item.finalName,
            fields: {
              album_id: targetAlbumId,
              tags: opts.tags.length ? JSON.stringify(opts.tags) : '',
            },
            onProgress: (loaded, t) => {
              admin.progress = ((i + (t ? loaded / t : 0)) / planned.length) * 100
            },
          }).promise
          uploadedCount++
        }
        admin.progress = ((i + 1) / planned.length) * 100
      } catch (e) {
        failedCount++
        toast(`「${item.finalName}」上传失败：${e.message}`, 'error')
      }
    }

    const parts = [`成功 ${uploadedCount} 张`]
    if (instantCount) parts.push(`其中秒传 ${instantCount} 张`)
    if (skippedCount) parts.push(`跳过 ${skippedCount} 张`)
    if (failedCount) parts.push(`失败 ${failedCount} 张`)
    toast(`传图完成：${parts.join('，')}`, failedCount ? 'error' : 'info')

    await loadAlbums(true)
    await loadTags()
    await loadMonths()
    if (showWall.value) resetWall(true)
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    admin.busy = false
    admin.progress = -1
    admin.statusText = ''
    admin.extracted = null
  }
}

async function doCreateAlbum() {
  const name = admin.albumName.trim()
  if (!name) return
  try {
    await api.post('/api/albums', { name })
    toast('相册已创建')
    admin.albumOpen = false
    admin.albumName = ''
    loadAlbums()
  } catch (e) {
    toast(e.message, 'error')
  }
}

async function doDeleteAlbum(a) {
  try {
    await api.post('/api/albums/delete', { id: a.id })
    toast('相册已删除')
    loadAlbums()
  } catch (e) {
    toast(e.message, 'error')
  }
}

function openRemoveConfirm() {
  if (!current.value) return
  admin.targetImage = current.value
  lightbox.open = false
  admin.removeConfirm = true
}

async function doRemoveImage() {
  const target = admin.targetImage
  if (!target) return
  try {
    await api.post('/api/images/delete', { id: target.id })
    toast('已从墙上拿掉 (私有文件不受影响)')
    admin.removeConfirm = false
    admin.targetImage = null
    lightbox.open = false
    loadAlbums(true)
    loadTags()
    loadMonths()
    if (showWall.value) resetWall(true)
  } catch (e) {
    toast(e.message, 'error')
  }
}
</script>

<template>
  <div
    class="page photos"
    :class="{ 'photos--drag': dragging }"
    @dragenter.prevent="auth.user && dragDepth++"
    @dragover.prevent
    @dragleave.prevent="dragDepth = Math.max(0, dragDepth - 1)"
    @drop.prevent="onDropPhotos"
  >
    <input ref="quickFolderInput" type="file" webkitdirectory directory multiple hidden @change="onQuickFolderPick" />

    <!-- 预检 / 批量上传进度条 -->
    <div v-if="precheck.active || admin.busy" class="photos__progress card">
      <div class="photos__progress-row mono">
        <span>{{ precheck.active ? precheck.text : admin.statusText }}</span>
        <span v-if="admin.progress >= 0">{{ Math.round(admin.progress) }}%</span>
      </div>
      <span v-if="admin.progress >= 0" class="rail"><span class="rail__fill" :style="{ '--p': admin.progress / 100 }" /></span>
    </div>

    <!-- 顶部栏：相册 / 时间线 切换 + 管理按钮 -->
    <div class="photos__top">
      <div class="photos__titlewrap">
        <template v-if="activeAlbum">
          <button class="btn btn--ghost btn--small" @click="backToAlbums"><Icon name="back" /> 相册</button>
          <h1 class="page-title">{{ activeAlbum.name }}</h1>
          <span class="mono muted">{{ total }} 张</span>
        </template>
        <template v-else>
          <div class="seg" role="tablist" aria-label="图床视图切换">
            <button
              class="seg__btn"
              :class="{ 'seg__btn--on': topMode === 'albums' }"
              role="tab"
              :aria-selected="topMode === 'albums'"
              @click="switchTopMode('albums')"
            >
              相册
            </button>
            <button
              class="seg__btn"
              :class="{ 'seg__btn--on': topMode === 'timeline' }"
              role="tab"
              :aria-selected="topMode === 'timeline'"
              @click="switchTopMode('timeline')"
            >
              时间线
            </button>
          </div>
          <span v-if="showWall" class="mono muted">{{ total }} 张</span>
          <span v-else class="mono muted">{{ albums.length }} 个相册</span>
        </template>
      </div>

      <div class="photos__admin">
        <div v-if="!showWall" class="viewswitch" role="group" aria-label="相册布局切换">
          <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': albumViewMode === 'card' }" title="卡片模式" @click="setAlbumViewMode('card')">
            <Icon name="grid" :size="14" />
          </button>
          <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': albumViewMode === 'list' }" title="列表模式" @click="setAlbumViewMode('list')">
            <Icon name="list" :size="14" />
          </button>
        </div>
        <div v-else class="viewswitch" role="group" aria-label="图片布局切换">
          <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': wallViewMode === 'grid' }" title="画廊模式" @click="setWallViewMode('grid')">
            <Icon name="grid" :size="14" />
          </button>
          <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': wallViewMode === 'list' }" title="列表模式" @click="setWallViewMode('list')">
            <Icon name="list" :size="14" />
          </button>
        </div>

        <template v-if="auth.user">
          <button v-if="showWall && images.length" class="btn" :class="{ 'btn--primary': selectMode }" @click="toggleSelectMode">
            <Icon name="check" :size="14" /> {{ selectMode ? '退出多选' : '多选' }}
          </button>
          <button v-if="!showWall || activeAlbum" class="btn" :disabled="admin.busy" @click="quickFolderInput?.click()">
            <Icon name="folderUp" /> 传文件夹
          </button>
          <button v-if="!showWall" class="btn btn--primary" @click="admin.albumOpen = true">
            <Icon name="plus" /> 新建相册
          </button>
          <button v-else class="btn btn--primary" :disabled="admin.busy" @click="openUploadModal">
            <Icon name="upload" /> 上传图片
          </button>
        </template>
      </div>
    </div>

    <!-- 搜索 + 排序 + 筛选工具栏 -->
    <div class="toolbar">
      <div class="searchbox">
        <Icon name="search" :size="14" class="searchbox__icon" />
        <input
          v-model="searchInput"
          class="searchbox__input"
          type="search"
          placeholder="搜索自定义标题、文件名、备注、相册或标签…"
        />
        <button v-if="searchInput" class="searchbox__clear" title="清空搜索" @click="clearSearch">
          <Icon name="close" :size="12" />
        </button>
      </div>

      <select v-model="filters.sort" class="input toolbar__sort" aria-label="排序方式" @change="onSortChange">
        <option v-for="opt in SORT_OPTIONS" :key="opt.value" :value="opt.value">{{ opt.label }}</option>
      </select>

      <button
        class="btn toolbar__filterbtn"
        :class="{ 'toolbar__filterbtn--on': filters.panelOpen || activeFilterCount > 0 }"
        @click="filters.panelOpen = !filters.panelOpen"
      >
        <Icon name="sliders" :size="14" />
        <span>筛选</span>
        <span v-if="activeFilterCount > 0" class="toolbar__badge mono">{{ activeFilterCount }}</span>
      </button>
    </div>

    <!-- 展开式结构化筛选面板 -->
    <div v-if="filters.panelOpen" class="fpanel card">
      <div class="fpanel__row">
        <span class="fpanel__label mono">快捷</span>
        <div class="fpanel__chips">
          <button class="chip" :class="{ 'chip--active': filters.favorite }" @click="toggleFavoriteFilter">
            <Icon :name="filters.favorite ? 'starFill' : 'star'" :size="12" /> 仅看星标
          </button>
          <button
            v-for="opt in ORIENTATION_OPTIONS.filter((o) => o.value)"
            :key="opt.value"
            class="chip"
            :class="{ 'chip--active': filters.orientation === opt.value }"
            @click="setOrientationFilter(opt.value)"
          >
            {{ opt.label }}
          </button>
        </div>
      </div>

      <div v-if="months.length" class="fpanel__row">
        <span class="fpanel__label mono">月份</span>
        <div class="fpanel__chips">
          <button
            v-for="m in months.slice(0, 18)"
            :key="m.month"
            class="chip"
            :class="{ 'chip--active': filters.month === m.month }"
            @click="setMonthFilter(m.month)"
          >
            {{ m.month }} <span class="photos__tagcount">{{ m.count }}</span>
          </button>
        </div>
      </div>

      <div v-if="tags.length" class="fpanel__row fpanel__row--tags">
        <div class="fpanel__taghead">
          <span class="fpanel__label mono">标签 (多选交集)</span>
          <input v-model="filters.tagSearch" class="input fpanel__tagsearch" placeholder="过滤标签…" />
        </div>
        <div class="fpanel__chips">
          <button
            v-for="t in filteredTagPool"
            :key="t.id"
            class="chip"
            :class="{ 'chip--active': filters.tags.includes(t.name) }"
            @click="toggleFilterTag(t.name)"
          >
            #{{ t.name }} <span class="photos__tagcount">{{ t.count }}</span>
          </button>
          <span v-if="!filteredTagPool.length" class="muted fpanel__empty">没有匹配的标签</span>
        </div>
      </div>
    </div>

    <!-- 已激活筛选条（仅激活时展示） -->
    <div v-if="hasActiveFilter" class="activebar">
      <span v-if="filters.q" class="pill">
        关键词：{{ filters.q }}
        <button class="pill__x" @click="clearSearch"><Icon name="close" :size="11" /></button>
      </span>
      <span v-if="filters.favorite" class="pill pill--star">
        <Icon name="starFill" :size="11" /> 星标
        <button class="pill__x" @click="toggleFavoriteFilter"><Icon name="close" :size="11" /></button>
      </span>
      <span v-if="filters.orientation" class="pill">
        {{ ORIENTATION_LABELS[filters.orientation] }}
        <button class="pill__x" @click="setOrientationFilter(filters.orientation)"><Icon name="close" :size="11" /></button>
      </span>
      <span v-if="filters.month" class="pill">
        <Icon name="calendar" :size="11" /> {{ filters.month }}
        <button class="pill__x" @click="setMonthFilter(filters.month)"><Icon name="close" :size="11" /></button>
      </span>
      <span v-for="t in filters.tags" :key="t" class="pill">
        #{{ t }}
        <button class="pill__x" @click="toggleFilterTag(t)"><Icon name="close" :size="11" /></button>
      </span>
      <button class="activebar__clear" @click="clearAllFilters">清空筛选</button>
    </div>

    <!-- 批量操作栏 -->
    <div v-if="selectMode && auth.user" class="batchbar card">
      <span class="mono">已选 <strong>{{ selectedCount }}</strong> 张</span>
      <button class="btn btn--small" @click="selectAllLoaded">
        {{ selectedCount === images.length && images.length ? '取消全选' : '全选当前' }}
      </button>
      <div class="batchbar__ops">
        <button class="btn btn--small" :disabled="!selectedCount || batch.busy" @click="doBatchFavorite(true)">
          <Icon name="starFill" :size="12" /> 标星
        </button>
        <button class="btn btn--small btn--primary" :disabled="!selectedCount || batch.busy" @click="openBatchModal">
          <Icon name="pencil" :size="12" /> 批量编辑
        </button>
        <button class="btn btn--small btn--danger" :disabled="!selectedCount || batch.busy" @click="batch.deleteConfirm = true">
          <Icon name="trash" :size="12" /> 拿掉
        </button>
      </div>
    </div>

    <!-- 相册墙 -->
    <template v-if="!showWall">
      <p v-if="auth.user" class="photos__drophint muted">点击进入具体相册即可上传图片；也可以直接将文件夹拖到此处自动建同名相册</p>
      <p v-if="loadingAlbums && !albums.length" class="photos__empty">加载中…</p>
      <p v-else-if="!albums.length" class="photos__empty">还没有相册</p>

      <div v-else-if="albumViewMode === 'card'" class="albums">
        <article v-for="a in albums" :key="a.id" class="album card" @click="openAlbum(a)">
          <div class="album__cover">
            <img v-if="a.cover_url" :src="a.cover_url" :alt="a.name" loading="lazy" decoding="async" />
            <Icon v-else name="image" :size="30" class="album__placeholder" />
            <span class="album__badge mono">{{ a.image_count }} 张</span>
            <button
              v-if="auth.user && !a.is_default && a.image_count === 0"
              class="album__del-float"
              title="删除空相册"
              @click.stop="doDeleteAlbum(a)"
            >
              <Icon name="trash" :size="13" />
            </button>
          </div>
          <div class="album__meta">
            <h2 class="album__name">{{ a.name }}</h2>
          </div>
        </article>
      </div>

      <div v-else class="albums-list card">
        <div v-for="a in albums" :key="a.id" class="album-row" @click="openAlbum(a)">
          <div class="album-row__cover">
            <img v-if="a.cover_url" :src="a.cover_url" :alt="a.name" loading="lazy" decoding="async" />
            <Icon v-else name="image" :size="20" class="album__placeholder" />
          </div>
          <div class="album-row__info">
            <strong class="album__name">{{ a.name }}</strong>
            <span class="mono muted">{{ a.image_count }} 张</span>
          </div>
          <button
            v-if="auth.user && !a.is_default && a.image_count === 0"
            class="btn btn--ghost btn--small btn--danger"
            title="删除空相册"
            @click.stop="doDeleteAlbum(a)"
          >
            <Icon name="trash" :size="13" />
          </button>
        </div>
      </div>
    </template>

    <!-- 图片流（相册内 / 时间线 / 搜索筛选结果） -->
    <template v-else>
      <p v-if="wallError" class="photos__empty">{{ wallError }}</p>
      <p v-else-if="loading && !images.length" class="photos__empty">加载中…</p>
      <p v-else-if="!loading && !images.length" class="photos__empty">
        {{ hasActiveFilter ? '没有符合当前搜索或筛选条件的图片' : '这里还是空的' }}
      </p>

      <template v-else>
        <section v-for="group in groupedImages" :key="group.key" class="tgroup">
          <header v-if="group.label" class="tgroup__head">
            <h2 class="tgroup__title">{{ group.label }}</h2>
            <span class="mono muted">{{ group.items.length }} 张</span>
          </header>

          <!-- 画廊模式 -->
          <div v-if="wallViewMode === 'grid'" class="wall">
            <figure
              v-for="{ img, index } in group.items"
              :key="img.id"
              class="wall__cell"
              :class="{ 'wall__cell--sel': selectedIds.has(img.id) }"
              :style="cellStyle(img)"
              @click="selectMode ? toggleSelectImage(img.id) : openLightbox(index)"
            >
              <img
                :src="img.thumb_url || img.url"
                :alt="displayName(img)"
                loading="lazy"
                decoding="async"
                @load="onImgLoad(img.id, $event)"
                @error="onImgFallback($event, img.url)"
              />
              <button
                v-if="auth.user"
                class="wall__check"
                :class="{ 'wall__check--on': selectedIds.has(img.id), 'wall__check--show': selectMode }"
                title="选择"
                @click.stop="toggleSelectImage(img.id)"
              >
                <Icon v-if="selectedIds.has(img.id)" name="check" :size="11" />
              </button>
              <button
                v-if="auth.user || img.is_favorite"
                class="wall__star"
                :class="{ 'wall__star--on': img.is_favorite }"
                :title="img.is_favorite ? '已星标' : '加星标'"
                @click.stop="auth.user ? quickToggleFavorite(img) : openLightbox(index)"
              >
                <Icon :name="img.is_favorite ? 'starFill' : 'star'" :size="13" />
              </button>
              <figcaption class="wall__cap">
                <span class="wall__cap-title">{{ displayName(img) }}</span>
              </figcaption>
            </figure>
          </div>

          <!-- 列表模式 -->
          <div v-else class="wall-list card">
            <div
              v-for="{ img, index } in group.items"
              :key="img.id"
              class="wall-row"
              :class="{ 'wall-row--sel': selectedIds.has(img.id) }"
            >
              <input
                v-if="auth.user && selectMode"
                type="checkbox"
                class="wall-row__cb"
                :checked="selectedIds.has(img.id)"
                @change="toggleSelectImage(img.id)"
              />
              <img
                :src="img.thumb_url || img.url"
                :alt="displayName(img)"
                class="wall-row__thumb"
                loading="lazy"
                decoding="async"
                @error="onImgFallback($event, img.url)"
                @click="selectMode ? toggleSelectImage(img.id) : openLightbox(index)"
              />
              <div class="wall-row__info" @click="selectMode ? toggleSelectImage(img.id) : openLightbox(index)">
                <div class="wall-row__head">
                  <Icon v-if="img.is_favorite" name="starFill" :size="13" class="wall-row__star" />
                  <span class="wall-row__name" :title="displayName(img)">{{ displayName(img) }}</span>
                  <span v-if="img.title && img.title !== img.orig_name" class="mono muted wall-row__orig">{{ img.orig_name }}</span>
                </div>
                <span class="mono muted">
                  {{ fmtBytes(img.size) }}
                  <template v-if="img.width && img.height"> · {{ img.width }}×{{ img.height }}</template>
                  · {{ fmtTime(displayDate(img)) }} · {{ img.album_name }}
                </span>
              </div>
              <div class="wall-row__ops">
                <button class="btn btn--small" title="复制直链" @click="copyText(absoluteUrl(img.url))">
                  <Icon name="copy" :size="13" /> 直链
                </button>
                <button class="btn btn--small" title="复制 Markdown" @click="copyMarkdown(img)">
                  <Icon name="markdown" :size="13" /> MD
                </button>
              </div>
            </div>
          </div>
        </section>
      </template>

      <div class="photos__more">
        <button v-if="images.length < total" class="btn" :disabled="loading" @click="loadMore()">
          {{ loading ? '加载中…' : '加载更多' }}
        </button>
      </div>
    </template>

    <!-- 上传前冲突 / 已存在提醒弹窗 -->
    <ConflictModal
      :open="conflict.open"
      kind-label="相册"
      :total-files="conflict.totalFiles"
      :dir-conflicts="conflict.dirConflicts"
      :name-conflicts="conflict.nameConflicts"
      :content-duplicates="conflict.contentDuplicates"
      @cancel="onConflictCancel"
      @confirm="onConflictConfirm"
    />

    <!-- 灯箱 + 信息/编辑抽屉 -->
    <transition name="fade">
      <div v-if="lightbox.open && current" class="lightbox" @click.self="lightbox.open = false">
        <div class="lightbox__main" @click.self="lightbox.open = false">
          <button class="lightbox__close btn btn--ghost" title="关闭 (Esc)" @click="lightbox.open = false">
            <Icon name="close" />
          </button>
          <button class="lightbox__nav lightbox__nav--prev" title="上一张 (←)" @click="step(-1)">
            <Icon name="left" :size="22" />
          </button>
          <figure class="lightbox__stage">
            <img :src="current.url" :alt="displayName(current)" />
            <figcaption class="lightbox__caption">
              <span class="lightbox__name">{{ displayName(current) }}</span>
              <span v-if="current.title && current.title !== current.orig_name" class="mono muted lightbox__orig">{{ current.orig_name }}</span>
              <p v-if="current.description" class="lightbox__desc">{{ current.description }}</p>
              <span class="mono muted">
                {{ fmtBytes(current.size) }}
                <template v-if="current.width && current.height"> · {{ current.width }}×{{ current.height }}</template>
                · {{ fmtTime(displayDate(current)) }} · {{ current.album_name }}
              </span>
              <span v-if="current.tags.length" class="lightbox__tags">
                <span v-for="t in current.tags" :key="t" class="lightbox__tag">
                  <span class="lightbox__hash">#</span>{{ t }}
                </span>
              </span>
              <span class="lightbox__ops">
                <button class="btn btn--small" @click="copyText(absoluteUrl(current.url))">
                  <Icon name="copy" :size="13" /> 复制直链
                </button>
                <button class="btn btn--small" @click="copyMarkdown(current)">
                  <Icon name="markdown" :size="13" /> 复制 MD
                </button>
                <button
                  v-if="auth.user"
                  class="btn btn--small"
                  :class="{ 'lightbox__starbtn--on': current.is_favorite }"
                  @click="quickToggleFavorite(current)"
                >
                  <Icon :name="current.is_favorite ? 'starFill' : 'star'" :size="13" />
                  {{ current.is_favorite ? '已星标' : '星标' }}
                </button>
                <button class="btn btn--small" :class="{ 'lightbox__infobtn--on': lightbox.infoOpen }" @click="toggleInfoDrawer">
                  <Icon name="info" :size="13" /> {{ auth.user ? '详情 / 编辑' : '图片信息' }}
                </button>
                <button v-if="auth.user" class="btn btn--small btn--danger" @click="openRemoveConfirm">
                  <Icon name="trash" :size="13" /> 拿掉
                </button>
              </span>
            </figcaption>
          </figure>
          <button class="lightbox__nav lightbox__nav--next" title="下一张 (→)" @click="step(1)">
            <Icon name="right" :size="22" />
          </button>
        </div>

        <!-- 侧边详情/编辑抽屉 -->
        <aside v-if="lightbox.infoOpen" class="drawer" @click.stop>
          <div class="drawer__head">
            <h3>{{ auth.user ? '编辑图片信息' : '图片详情' }}</h3>
            <button class="btn btn--ghost btn--small" @click="lightbox.infoOpen = false"><Icon name="close" :size="13" /></button>
          </div>

          <div class="drawer__specs mono">
            <div><span class="muted">原文件名</span><span>{{ current.orig_name }}</span></div>
            <div v-if="current.width && current.height"><span class="muted">分辨率</span><span>{{ current.width }} × {{ current.height }}</span></div>
            <div><span class="muted">大小</span><span>{{ fmtBytes(current.size) }}</span></div>
            <div><span class="muted">上传时间</span><span>{{ fmtTime(current.created_at) }}</span></div>
            <div v-if="current.taken_at"><span class="muted">拍摄时间</span><span>{{ fmtTime(current.taken_at) }}</span></div>
            <div><span class="muted">所属相册</span><span>{{ current.album_name }}</span></div>
          </div>

          <form v-if="auth.user" class="drawer__form" @submit.prevent="saveMetaDrawer">
            <label class="drawer__field">
              <span class="mono">自定义名称（不改直链 URL）</span>
              <input v-model="editMeta.title" class="input" maxlength="120" placeholder="如：2025国际ACM比赛" />
            </label>
            <label class="drawer__field">
              <span class="mono">备注 / 描述</span>
              <textarea v-model="editMeta.description" class="input drawer__textarea" rows="3" maxlength="500" placeholder="记录拍摄背景、地点或人物…" />
            </label>
            <label class="drawer__field">
              <span class="mono">拍摄时间</span>
              <div class="drawer__date">
                <input v-model="editMeta.takenLocal" class="input" type="datetime-local" @input="editMeta.clearTaken = false" />
                <button
                  v-if="editMeta.takenLocal || current.taken_at"
                  type="button"
                  class="btn btn--small"
                  @click="editMeta.takenLocal = ''; editMeta.clearTaken = true"
                >
                  清空
                </button>
              </div>
            </label>
            <label class="drawer__field">
              <span class="mono">所属相册</span>
              <select v-model="editMeta.albumId" class="input">
                <option v-for="a in albums" :key="a.id" :value="a.id">{{ a.name }}</option>
              </select>
            </label>
            <label class="drawer__field">
              <span class="mono">标签（逗号分隔）</span>
              <input v-model="editMeta.tagsText" class="input" placeholder="ACM, 获奖, 杭州" />
            </label>
            <label class="drawer__check">
              <input v-model="editMeta.isFavorite" type="checkbox" />
              <span>设为星标精选</span>
            </label>
            <button class="btn btn--primary drawer__save" type="submit" :disabled="editMeta.saving">
              {{ editMeta.saving ? '保存中…' : '保存修改' }}
            </button>
          </form>
        </aside>
      </div>
    </transition>

    <!-- 批量编辑弹窗 -->
    <Modal v-if="batch.open" :title="`批量编辑 (${selectedCount} 张)`" @close="batch.open = false">
      <div class="upform">
        <label class="upform__field mono">
          移动到相册
          <select v-model="batch.albumId" class="input">
            <option value="">保持原相册不变</option>
            <option v-for="a in albums" :key="a.id" :value="a.id">{{ a.name }}</option>
          </select>
        </label>
        <label class="upform__field mono">
          星标状态
          <select v-model="batch.favoriteMode" class="input">
            <option value="keep">保持不变</option>
            <option value="yes">全部设为星标</option>
            <option value="no">全部取消星标</option>
          </select>
        </label>
        <label class="upform__field mono">
          追加标签（逗号分隔，保留原有标签）
          <input v-model="batch.addTags" class="input" placeholder="2025, 精选" />
        </label>
        <label class="upform__field mono">
          统一添加标题前缀（留空不改）
          <input v-model="batch.titlePrefix" class="input" placeholder="例如：2025国际ACM - " />
        </label>
      </div>
      <template #footer>
        <button class="btn" @click="batch.open = false">取消</button>
        <button class="btn btn--primary" :disabled="batch.busy" @click="doBatchMeta">
          {{ batch.busy ? '更新中…' : '应用修改' }}
        </button>
      </template>
    </Modal>

    <!-- 批量拿掉确认 -->
    <Modal v-if="batch.deleteConfirm" title="批量从墙上拿掉" @close="batch.deleteConfirm = false">
      <p class="photos__confirm">确定把已选的 {{ selectedCount }} 张图片从图床拿掉？仅删除图床指向，私有存储文件不受影响。</p>
      <template #footer>
        <button class="btn" @click="batch.deleteConfirm = false">取消</button>
        <button class="btn btn--primary" :disabled="batch.busy" @click="doBatchDelete">
          {{ batch.busy ? '处理中…' : '确认拿掉' }}
        </button>
      </template>
    </Modal>

    <!-- 传图（支持选图 / 选文件夹 + 指定相册或按文件夹建同名相册） -->
    <Modal v-if="admin.uploadOpen" title="传图到图床" @close="admin.uploadOpen = false">
      <div class="upform">
        <div class="upform__picks">
          <button class="btn" @click="uploadInput?.click()"><Icon name="image" /> 选择图片</button>
          <button class="btn" @click="folderInput?.click()"><Icon name="folderUp" /> 选择文件夹</button>
        </div>
        <input ref="uploadInput" type="file" accept=".jpg,.jpeg,.png,.gif,.webp,.avif" multiple hidden @change="onPickUploadFiles" />
        <input ref="folderInput" type="file" webkitdirectory directory multiple hidden @change="onPickUploadFolder" />
        <p v-if="admin.extracted?.items?.length" class="muted upform__files">
          已选 {{ admin.extracted.items.length }} 个文件<template v-if="admin.extracted.rootFolders.length">（来自文件夹：{{ admin.extracted.rootFolders.join('、') }}）</template>：
          {{ admin.extracted.items.map((f) => f.name).slice(0, 3).join('、') }}{{ admin.extracted.items.length > 3 ? ' …' : '' }}
        </p>

        <div class="upform__modes">
          <label class="upform__mode">
            <input v-model="admin.albumMode" type="radio" value="existing" />
            <span>已有相册</span>
          </label>
          <label v-if="admin.extracted?.rootFolders?.length" class="upform__mode">
            <input v-model="admin.albumMode" type="radio" value="folder" />
            <span>按文件夹名建新相册</span>
          </label>
          <label class="upform__mode">
            <input v-model="admin.albumMode" type="radio" value="new" />
            <span>自定义新相册</span>
          </label>
        </div>

        <label v-if="admin.albumMode === 'existing'" class="upform__field mono">
          目标相册
          <select v-model="admin.albumId" class="input">
            <option value="">默认相册</option>
            <option v-for="a in albums.filter((x) => !x.is_default)" :key="a.id" :value="a.id">{{ a.name }}</option>
          </select>
        </label>
        <label v-else-if="admin.albumMode === 'new'" class="upform__field mono">
          新相册名称
          <input v-model="admin.newAlbumName" class="input" placeholder="输入相册名" />
        </label>
        <p v-else class="muted upform__files">
          将自动创建同名相册：<strong>{{ admin.extracted?.rootFolders?.join('、') }}</strong>（如已存在会弹窗提醒手动改名）
        </p>

        <label class="upform__field mono">
          标签 (逗号分隔, 可空)
          <input v-model="admin.tagsInput" class="input" placeholder="风景, 旅行" />
        </label>
      </div>
      <template #footer>
        <button class="btn" @click="admin.uploadOpen = false">取消</button>
        <button class="btn btn--primary" :disabled="!admin.extracted?.items?.length || admin.busy" @click="submitUploadModal">
          开始检查并上传
        </button>
      </template>
    </Modal>

    <!-- 新建相册 -->
    <Modal v-if="admin.albumOpen" title="新建相册" @close="admin.albumOpen = false">
      <input v-model="admin.albumName" class="input" placeholder="相册名" autofocus @keyup.enter="doCreateAlbum" />
      <template #footer>
        <button class="btn" @click="admin.albumOpen = false">取消</button>
        <button class="btn btn--primary" :disabled="!admin.albumName.trim()" @click="doCreateAlbum">创建</button>
      </template>
    </Modal>

    <!-- 拿掉确认 -->
    <Modal v-if="admin.removeConfirm" title="从墙上拿掉" @close="admin.removeConfirm = false">
      <p class="photos__confirm">把「{{ displayName(admin.targetImage) }}」从图床拿掉? 只是删掉这条指向, 私有区的文件还在。</p>
      <template #footer>
        <button class="btn" @click="admin.removeConfirm = false">取消</button>
        <button class="btn btn--primary" @click="doRemoveImage">拿掉</button>
      </template>
    </Modal>
  </div>
</template>

<style scoped>
.photos {
  transition: outline-color .2s;
}

.photos--drag {
  outline: 2px dashed var(--red);
  outline-offset: 8px;
}

.photos__progress {
  display: flex;
  flex-direction: column;
  gap: 8px;
  margin-bottom: 18px;
  padding: 12px 14px;
  border-left: 3px solid var(--red);
}

.photos__progress-row {
  display: flex;
  justify-content: space-between;
  gap: 10px;
  color: var(--ink);
}

.photos__top {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 14px;
  margin-bottom: 16px;
  flex-wrap: wrap;
}

.photos__titlewrap {
  display: flex;
  align-items: center;
  gap: 12px;
  flex-wrap: wrap;
}

.seg {
  display: inline-flex;
  padding: 3px;
  border: 1px solid var(--soft);
  border-radius: 8px;
  background: var(--paper-raised);
}

.seg__btn {
  padding: 6px 16px;
  border: 0;
  border-radius: 6px;
  background: transparent;
  color: var(--muted);
  font: 600 14px var(--font-display);
  cursor: pointer;
  transition: all .2s var(--ease-out);
}

.seg__btn--on {
  background: var(--ink);
  color: var(--paper);
}

.photos__admin {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
}

/* 搜索 + 排序 + 筛选栏 */
.toolbar {
  display: flex;
  align-items: center;
  gap: 10px;
  margin-bottom: 14px;
  flex-wrap: wrap;
}

.searchbox {
  position: relative;
  flex: 1;
  min-width: 220px;
  display: flex;
  align-items: center;
}

.searchbox__icon {
  position: absolute;
  left: 11px;
  color: var(--muted);
  pointer-events: none;
}

.searchbox__input {
  width: 100%;
  padding: 8px 30px 8px 32px;
  border: 1px solid var(--soft);
  border-radius: 6px;
  background: var(--paper-raised);
  color: var(--ink);
  font: inherit;
  font-size: 13.5px;
  outline: none;
  transition: border-color .2s;
}

.searchbox__input:focus {
  border-color: var(--ink);
}

.searchbox__clear {
  position: absolute;
  right: 8px;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 22px;
  height: 22px;
  border: 0;
  border-radius: 50%;
  background: transparent;
  color: var(--muted);
  cursor: pointer;
}

.toolbar__sort {
  width: auto;
  min-width: 122px;
  padding: 7px 10px;
  font-size: 13px;
}

.toolbar__filterbtn {
  display: inline-flex;
  align-items: center;
  gap: 6px;
}

.toolbar__filterbtn--on {
  border-color: var(--ink);
  background: var(--ink);
  color: var(--paper);
}

.toolbar__badge {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-width: 18px;
  height: 18px;
  padding: 0 5px;
  border-radius: 999px;
  background: var(--red);
  color: #fff;
  font-size: 11px;
}

/* 筛选面板 */
.fpanel {
  display: flex;
  flex-direction: column;
  gap: 12px;
  padding: 14px 16px;
  margin-bottom: 14px;
}

.fpanel__row {
  display: flex;
  align-items: flex-start;
  gap: 12px;
  flex-wrap: wrap;
}

.fpanel__row--tags {
  flex-direction: column;
  gap: 8px;
}

.fpanel__taghead {
  display: flex;
  align-items: center;
  gap: 10px;
  width: 100%;
  flex-wrap: wrap;
}

.fpanel__tagsearch {
  max-width: 200px;
  padding: 4px 9px;
  font-size: 12.5px;
}

.fpanel__label {
  min-width: 50px;
  padding-top: 4px;
  font-size: 11.5px;
  color: var(--muted);
  text-transform: uppercase;
  letter-spacing: .06em;
}

.fpanel__chips {
  display: flex;
  gap: 7px;
  flex-wrap: wrap;
  flex: 1;
}

.fpanel__empty {
  font-size: 12.5px;
}

.photos__tagcount {
  margin-left: 4px;
  opacity: .6;
  font-size: 10px;
}

/* 已激活筛选条 */
.activebar {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
  margin-bottom: 14px;
}

.pill {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  padding: 3px 8px 3px 10px;
  border-radius: 999px;
  border: 1px solid var(--soft);
  background: var(--paper-raised);
  font-size: 12px;
  color: var(--ink);
}

.pill--star {
  border-color: #d9a032;
  color: #9e6b0d;
}

.pill__x {
  display: inline-flex;
  padding: 2px;
  border: 0;
  background: transparent;
  color: var(--muted);
  cursor: pointer;
}

.pill__x:hover {
  color: var(--red);
}

.activebar__clear {
  border: 0;
  background: transparent;
  color: var(--red);
  font-size: 12.5px;
  cursor: pointer;
  padding: 2px 6px;
}

/* 批量操作条 */
.batchbar {
  display: flex;
  align-items: center;
  gap: 12px;
  flex-wrap: wrap;
  padding: 10px 14px;
  margin-bottom: 16px;
  border-left: 3px solid var(--ink);
}

.batchbar__ops {
  margin-left: auto;
  display: flex;
  gap: 8px;
  flex-wrap: wrap;
}

.photos__drophint {
  margin: -4px 0 16px;
  font-size: 12.5px;
}

.photos__empty {
  padding: 60px 0;
  text-align: center;
  color: var(--muted);
}

/* 相册墙 */
.albums {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(200px, 1fr));
  gap: 18px;
}

.album {
  cursor: pointer;
  overflow: hidden;
  transition: transform .3s var(--ease-out), box-shadow .3s var(--ease-out);
}

.album:hover {
  transform: translateY(-3px);
  box-shadow: 0 12px 28px rgba(24, 23, 18, .12);
}

.album__cover {
  position: relative;
  aspect-ratio: 4 / 3;
  background: var(--softer);
  display: flex;
  align-items: center;
  justify-content: center;
  overflow: hidden;
}

.album__badge {
  position: absolute;
  right: 8px;
  bottom: 8px;
  padding: 2px 8px;
  border-radius: 999px;
  background: rgba(24, 23, 18, .72);
  color: var(--paper);
}

.album__del-float {
  position: absolute;
  top: 8px;
  right: 8px;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 28px;
  height: 28px;
  border: 0;
  border-radius: 50%;
  background: rgba(250, 247, 240, .9);
  color: var(--red);
  cursor: pointer;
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

.albums-list,
.wall-list {
  overflow: hidden;
}

.album-row,
.wall-row {
  display: flex;
  align-items: center;
  gap: 12px;
  padding: 10px 14px;
  border-bottom: 1px solid var(--softer);
  cursor: pointer;
}

.wall-row--sel {
  background: rgba(196, 60, 47, .07);
}

.wall-row__cb {
  accent-color: var(--red);
  width: 16px;
  height: 16px;
}

.album-row:last-child,
.wall-row:last-child {
  border-bottom: 0;
}

.album-row:hover,
.wall-row:hover {
  background: rgba(24, 23, 18, .03);
}

.album-row__cover,
.wall-row__thumb {
  width: 56px;
  height: 44px;
  border-radius: 4px;
  background: var(--softer);
  object-fit: cover;
  display: flex;
  align-items: center;
  justify-content: center;
  overflow: hidden;
  flex: none;
}

.album-row__cover img {
  width: 100%;
  height: 100%;
  object-fit: cover;
}

.album-row__info,
.wall-row__info {
  flex: 1;
  min-width: 0;
  display: flex;
  flex-direction: column;
  gap: 3px;
}

.wall-row__head {
  display: flex;
  align-items: center;
  gap: 6px;
  min-width: 0;
}

.wall-row__star {
  color: #d99b1c;
  flex: none;
}

.wall-row__name {
  font-size: 14px;
  font-weight: 600;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.wall-row__orig {
  font-size: 11px;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.wall-row__ops {
  display: flex;
  gap: 6px;
  flex: none;
}

.album__cover img {
  width: 100%;
  height: 100%;
  object-fit: cover;
  transition: transform .5s var(--ease-out);
}

.album:hover .album__cover img {
  transform: scale(1.04);
}

.album__placeholder {
  color: var(--muted);
  opacity: .5;
}

.album__meta {
  display: flex;
  align-items: baseline;
  gap: 10px;
  padding: 12px 14px;
}

.album__name {
  font: 700 1rem var(--font-display);
  flex: 1;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

/* 时间线分组 */
.tgroup {
  margin-bottom: 24px;
}

.tgroup__head {
  position: sticky;
  top: var(--topbar-height);
  z-index: 15;
  display: flex;
  align-items: baseline;
  gap: 10px;
  padding: 8px 0 10px;
  margin-bottom: 8px;
  background: rgba(243, 239, 231, .92);
  backdrop-filter: blur(8px);
}

.tgroup__title {
  font: 800 1.05rem var(--font-display);
  letter-spacing: -.02em;
}

/* 图片流 */
.wall {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
}

.wall::after {
  content: '';
  flex-grow: 1000000;
}

.wall__cell {
  position: relative;
  height: 190px;
  max-width: 100%;
  overflow: hidden;
  border-radius: 4px;
  background: var(--softer);
  cursor: zoom-in;
}

.wall__cell--sel {
  outline: 3px solid var(--red);
  outline-offset: -3px;
}

.wall__cell img {
  width: 100%;
  height: 100%;
  object-fit: cover;
  transition: transform .4s var(--ease-out), filter .4s var(--ease-out);
}

.wall__cell:hover img {
  transform: scale(1.03);
  filter: brightness(1.03);
}

.wall__check {
  position: absolute;
  top: 8px;
  left: 8px;
  z-index: 3;
  width: 22px;
  height: 22px;
  border-radius: 50%;
  border: 2px solid rgba(255, 255, 255, .92);
  background: rgba(24, 23, 18, .42);
  color: #fff;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  cursor: pointer;
  opacity: 0;
  transition: opacity .15s, background .15s;
}

.wall__cell:hover .wall__check,
.wall__check--show,
.wall__check--on {
  opacity: 1;
}

.wall__check--on {
  background: var(--red);
  border-color: var(--red);
}

.wall__star {
  position: absolute;
  top: 8px;
  right: 8px;
  z-index: 3;
  width: 26px;
  height: 26px;
  border: 0;
  border-radius: 50%;
  background: rgba(24, 23, 18, .48);
  color: #fff;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  cursor: pointer;
  opacity: 0;
  transition: opacity .15s, transform .15s;
}

.wall__cell:hover .wall__star,
.wall__star--on {
  opacity: 1;
}

.wall__star--on {
  color: #ffca3a;
  background: rgba(24, 23, 18, .66);
}

.wall__cap {
  position: absolute;
  inset: auto 0 0 0;
  padding: 18px 8px 6px;
  background: linear-gradient(transparent, rgba(17, 16, 15, .74));
  color: #f6f2ea;
  font-size: 12px;
  opacity: 0;
  transition: opacity .2s;
  pointer-events: none;
}

.wall__cell:hover .wall__cap {
  opacity: 1;
}

.wall__cap-title {
  display: block;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.photos__more {
  display: flex;
  justify-content: center;
  padding: 28px 0;
}

/* 灯箱 + 抽屉 */
.lightbox {
  position: fixed;
  inset: 0;
  z-index: 70;
  display: flex;
  background: rgba(17, 16, 15, .94);
}

.lightbox__main {
  position: relative;
  flex: 1;
  min-width: 0;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 10px;
  padding: 40px 16px;
}

.lightbox__stage {
  max-width: min(1050px, 86vw);
  max-height: 100%;
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 10px;
}

.lightbox__stage img {
  max-height: 68vh;
  max-width: 100%;
  object-fit: contain;
  box-shadow: 0 20px 60px rgba(0, 0, 0, .5);
}

.lightbox__caption {
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 6px;
  color: #e4ddd0;
  text-align: center;
  max-width: 680px;
}

.lightbox__name {
  font-size: 16px;
  font-weight: 700;
}

.lightbox__orig {
  font-size: 11.5px;
}

.lightbox__desc {
  font-size: 13px;
  color: #c7bfb2;
  line-height: 1.5;
}

.lightbox__caption .muted {
  color: #938c84;
}

.lightbox__tags {
  display: flex;
  flex-wrap: wrap;
  justify-content: center;
  gap: 6px;
}

.lightbox__tag {
  display: inline-flex;
  align-items: center;
  gap: 2px;
  padding: 2px 10px;
  border-radius: 999px;
  background: rgba(243, 239, 231, .11);
  border: 1px solid rgba(243, 239, 231, .22);
  color: #f3efe7;
  font-size: 11.5px;
}

.lightbox__hash {
  color: var(--red);
  font-weight: 700;
}

.lightbox__ops {
  display: flex;
  gap: 8px;
  flex-wrap: wrap;
  justify-content: center;
  margin-top: 4px;
}

.lightbox__ops .btn {
  border-color: #4a4540;
  color: #d7d0c3;
}

.lightbox__ops .btn:hover {
  border-color: var(--red);
  color: var(--red);
}

.lightbox__starbtn--on {
  border-color: #d9a032 !important;
  color: #ffca3a !important;
}

.lightbox__infobtn--on {
  border-color: #f3efe7 !important;
  background: rgba(243, 239, 231, .14) !important;
  color: #fff !important;
}

.lightbox__close {
  position: absolute;
  top: 14px;
  right: 14px;
  color: #d7d0c3;
}

.lightbox__nav {
  flex: none;
  display: flex;
  align-items: center;
  justify-content: center;
  width: 44px;
  height: 44px;
  border: 1px solid #4a4540;
  border-radius: 50%;
  background: none;
  color: #d7d0c3;
  cursor: pointer;
  transition: all .25s var(--ease-out);
}

.lightbox__nav:hover {
  border-color: var(--red);
  color: var(--red);
}

/* 详情/编辑侧栏 */
.drawer {
  width: 340px;
  flex: none;
  background: var(--paper);
  color: var(--ink);
  border-left: 1px solid var(--soft);
  padding: 18px 18px 24px;
  overflow-y: auto;
  display: flex;
  flex-direction: column;
  gap: 16px;
}

.drawer__head {
  display: flex;
  align-items: center;
  justify-content: space-between;
}

.drawer__head h3 {
  font: 700 1rem var(--font-display);
}

.drawer__specs {
  display: flex;
  flex-direction: column;
  gap: 6px;
  padding: 12px;
  border-radius: 8px;
  background: var(--paper-raised);
  border: 1px solid var(--soft);
  font-size: 12px;
}

.drawer__specs > div {
  display: flex;
  justify-content: space-between;
  gap: 10px;
}

.drawer__specs span:last-child {
  text-align: right;
  word-break: break-all;
}

.drawer__form {
  display: flex;
  flex-direction: column;
  gap: 12px;
}

.drawer__field {
  display: flex;
  flex-direction: column;
  gap: 5px;
}

.drawer__field > .mono {
  font-size: 11px;
  color: var(--muted);
}

.drawer__textarea {
  resize: vertical;
  min-height: 68px;
}

.drawer__date {
  display: flex;
  gap: 6px;
}

.drawer__date .input {
  flex: 1;
  min-width: 0;
}

.drawer__check {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-size: 13.5px;
  cursor: pointer;
}

.drawer__check input {
  accent-color: var(--red);
  width: 15px;
  height: 15px;
}

.drawer__save {
  justify-content: center;
  padding: 9px;
}

/* 传图表单 */
.upform {
  display: flex;
  flex-direction: column;
  gap: 14px;
}

.upform__picks {
  display: flex;
  gap: 10px;
  flex-wrap: wrap;
}

.upform__modes {
  display: flex;
  gap: 14px;
  flex-wrap: wrap;
}

.upform__mode {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: 13px;
  cursor: pointer;
}

.upform__mode input {
  accent-color: var(--red);
}

.upform__files {
  font-size: 13px;
  line-height: 1.5;
}

.upform__field {
  display: flex;
  flex-direction: column;
  gap: 6px;
  color: var(--muted);
  text-transform: uppercase;
  letter-spacing: .08em;
}

.photos__confirm {
  font-size: 14px;
  line-height: 1.7;
}

@media (max-width: 860px) {
  .lightbox {
    flex-direction: column;
  }

  .drawer {
    width: 100%;
    max-height: 46vh;
    border-left: 0;
    border-top: 1px solid var(--soft);
  }
}

@media (max-width: 720px) {
  .photos__drophint {
    display: none;
  }

  .albums {
    grid-template-columns: repeat(auto-fill, minmax(150px, 1fr));
    gap: 12px;
  }

  .wall__cell {
    height: 130px;
  }

  .lightbox__nav {
    position: absolute;
    top: 42%;
    transform: translateY(-50%);
    background: rgba(17, 16, 15, .58);
  }

  .lightbox__nav--prev {
    left: 10px;
  }

  .lightbox__nav--next {
    right: 10px;
  }
}
</style>
