<script setup>
import { computed, onBeforeUnmount, onMounted, reactive, ref } from 'vue'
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
import { auth, toast, absoluteUrl, copyText } from '../store'
import { fmtBytes, fmtTime, isImageName } from '../format'
import Icon from '../components/Icon.vue'
import Modal from '../components/Modal.vue'
import ConflictModal from '../components/ConflictModal.vue'

const MAX_IMAGE_BYTES = 20 * 1024 * 1024

// ---------- 数据 ----------
const albums = ref([])
const tags = ref([])
const activeTag = ref('')
const activeAlbum = ref(null) // null = 相册墙 (除非按标签筛选); 对象 = 进册看图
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

function setAlbumViewMode(m) {
  albumViewMode.value = m
  localStorage.setItem('yukipan_album_view', m)
}

function setWallViewMode(m) {
  wallViewMode.value = m
  localStorage.setItem('yukipan_wall_view', m)
}

const showWall = computed(() => Boolean(activeAlbum.value || activeTag.value))

// 图片宽高比 (API 不带尺寸, 加载后记录, 用于 justified 布局)
const ratios = reactive({})
const PER_PAGE = 50
const ROW_H = 190

async function loadAlbums() {
  loadingAlbums.value = true
  try {
    albums.value = await api.get('/api/albums')
  } catch (e) {
    toast(e.message, 'error')
  } finally {
    loadingAlbums.value = false
  }
}

async function loadTags() {
  try {
    tags.value = await api.get('/api/tags')
  } catch {
    tags.value = []
  }
}

async function loadMore(forceSeq) {
  if (forceSeq === undefined && loading.value) return
  const seq = forceSeq ?? ++wallReqSeq
  loading.value = true
  wallError.value = ''
  try {
    const data = await api.get('/api/images/list', {
      album_id: activeAlbum.value?.id,
      tag: activeTag.value || undefined,
      page: page.value + 1,
      per_page: PER_PAGE,
    })
    if (seq !== wallReqSeq) return
    images.value.push(...data.items)
    total.value = data.total
    page.value = data.page
  } catch (e) {
    if (seq !== wallReqSeq) return
    wallError.value = e.message
  } finally {
    if (seq === wallReqSeq) loading.value = false
  }
}

function resetWall() {
  const seq = ++wallReqSeq
  images.value = []
  page.value = 0
  total.value = 0
  loadMore(seq)
}

function openAlbum(a) {
  activeAlbum.value = a
  resetWall()
}

function backToAlbums() {
  activeAlbum.value = null
  activeTag.value = ''
  lightbox.open = false
  loadAlbums()
}

function pickTag(name) {
  activeTag.value = activeTag.value === name ? '' : name
  if (showWall.value) resetWall()
}

function clearTag() {
  if (!activeTag.value) return
  activeTag.value = ''
  if (activeAlbum.value) resetWall()
}

onMounted(() => {
  loadAlbums()
  loadTags()
})

function onImgLoad(id, e) {
  const img = e.target
  if (img.naturalWidth && img.naturalHeight) ratios[id] = img.naturalWidth / img.naturalHeight
}

// 缩略图加载失败 (或后端还没给 thumb_url) 时回退原图, 只回退一次防死循环
function onImgFallback(e, url) {
  if (e.target.dataset.fbk) return
  e.target.dataset.fbk = '1'
  e.target.src = url
}

function cellStyle(img) {
  const r = ratios[img.id] || 1.5
  return { flexGrow: Math.round(r * ROW_H), flexBasis: `${Math.round(r * ROW_H)}px` }
}

// ---------- 灯箱 ----------
const lightbox = reactive({ open: false, index: 0 })
const current = computed(() => images.value[lightbox.index] || null)

function openLightbox(i) {
  lightbox.index = i
  lightbox.open = true
}

function step(d) {
  const n = images.value.length
  if (!n) return
  lightbox.index = (lightbox.index + d + n) % n
  if (lightbox.index >= n - 3 && images.value.length < total.value) loadMore()
}

function onKey(e) {
  if (!lightbox.open) return
  if (e.key === 'Escape') lightbox.open = false
  else if (e.key === 'ArrowLeft') step(-1)
  else if (e.key === 'ArrowRight') step(1)
}

onMounted(() => document.addEventListener('keydown', onKey))
onBeforeUnmount(() => document.removeEventListener('keydown', onKey))

// ---------- 管理（上传图片 + 上传文件夹建同名相册 + 预检冲突弹窗） ----------
const admin = reactive({
  uploadOpen: false,
  extracted: null, // extractFromInput/Drop result
  albumMode: 'existing', // 'existing' | 'folder' | 'new'
  albumId: '',
  newAlbumName: '',
  tagsInput: '',
  busy: false,
  statusText: '',
  progress: -1, // -1 未开始
  albumOpen: false,
  albumName: '',
  tagEditOpen: false,
  tagEditValue: '',
  removeConfirm: false,
  targetImage: null, // 快照: 避免灯箱关闭后 current 变动引发空指针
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
    // 兼容旧后端: 回退拉取第一页列表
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

  // 过滤非图片与超大图片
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
    await loadAlbums()
    const albumNameSet = new Set(albums.value.map((a) => a.name))
    const defaultAlbum = albums.value.find((a) => a.is_default) || null

    // 1. 同名相册检测（仅从有合法图片的文件夹提取，且并入同批其他文件夹名防互撞）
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

    // 2. 同名图片检测（传到已有相册时查该相册全部 orig_name；新相册内只查本批同名）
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

    // 3. 批量计算 SHA-256 并向后端查询已存在的内容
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
        // 先尝试图床秒传（若图已在私有存储或别的相册中，零字节挂入目标相册）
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

    await loadAlbums()
    await loadTags()
    if (showWall.value) resetWall()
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

function openTagEdit() {
  if (!current.value) return
  admin.targetImage = current.value
  admin.tagEditValue = (current.value.tags || []).join(', ')
  lightbox.open = false
  admin.tagEditOpen = true
}

function openRemoveConfirm() {
  if (!current.value) return
  admin.targetImage = current.value
  lightbox.open = false
  admin.removeConfirm = true
}

async function doSetTags() {
  const target = admin.targetImage
  if (!target) return
  const list = admin.tagEditValue.split(/[,，]/).map((s) => s.trim()).filter(Boolean)
  try {
    await api.post('/api/images/tags', { id: target.id, tags: list })
    toast('标签已更新')
    admin.tagEditOpen = false
    admin.targetImage = null
    loadTags()
    if (showWall.value) resetWall()
  } catch (e) {
    toast(e.message, 'error')
  }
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
    loadAlbums()
    loadTags()
    if (showWall.value) resetWall()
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

    <!-- 标签筛选栏 -->
    <div v-if="tags.length" class="photos__tags">
      <button class="chip" :class="{ 'chip--active': !activeTag }" @click="clearTag">全部</button>
      <button
        v-for="t in tags"
        :key="t.id"
        class="chip"
        :class="{ 'chip--active': activeTag === t.name }"
        @click="pickTag(t.name)"
      >
        {{ t.name }} <span class="photos__tagcount">{{ t.count }}</span>
      </button>
    </div>

    <!-- 相册墙 -->
    <template v-if="!showWall">
      <div class="photos__head">
        <h1 class="page-title">相册</h1>
        <div class="photos__admin">
          <div class="viewswitch" role="group" aria-label="相册布局切换">
            <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': albumViewMode === 'card' }" title="卡片模式" @click="setAlbumViewMode('card')">
              <Icon name="grid" :size="14" />
            </button>
            <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': albumViewMode === 'list' }" title="列表模式" @click="setAlbumViewMode('list')">
              <Icon name="list" :size="14" />
            </button>
          </div>
          <template v-if="auth.user">
            <button class="btn" :disabled="admin.busy" @click="quickFolderInput?.click()"><Icon name="folderUp" /> 传文件夹</button>
            <button class="btn btn--primary" @click="admin.albumOpen = true"><Icon name="plus" /> 新建相册</button>
          </template>
        </div>
      </div>
      <p v-if="auth.user" class="photos__drophint muted">点击进入具体相册即可上传图片；也可以直接将文件夹拖到此处自动建同名相册</p>
      <p v-if="loadingAlbums && !albums.length" class="photos__empty">加载中…</p>
      <p v-else-if="!albums.length" class="photos__empty">还没有相册</p>

      <!-- 相册卡片模式 -->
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

      <!-- 相册列表模式 -->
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

    <!-- 图片流（相册内 或 按标签筛选） -->
    <template v-else>
      <div class="photos__head">
        <button class="btn btn--ghost" @click="backToAlbums"><Icon name="back" /> 相册</button>
        <h1 class="page-title">{{ activeAlbum ? activeAlbum.name : `#${activeTag}` }}</h1>
        <span class="mono muted">{{ total }} 张</span>
        <div class="photos__admin">
          <div class="viewswitch" role="group" aria-label="图片布局切换">
            <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': wallViewMode === 'grid' }" title="画廊模式" @click="setWallViewMode('grid')">
              <Icon name="grid" :size="14" />
            </button>
            <button class="viewswitch__btn" :class="{ 'viewswitch__btn--on': wallViewMode === 'list' }" title="列表模式" @click="setWallViewMode('list')">
              <Icon name="list" :size="14" />
            </button>
          </div>
          <template v-if="auth.user">
            <button v-if="activeAlbum" class="btn" :disabled="admin.busy" @click="quickFolderInput?.click()"><Icon name="folderUp" /> 传文件夹</button>
            <button class="btn btn--primary" :disabled="admin.busy" @click="openUploadModal"><Icon name="upload" /> 上传图片</button>
          </template>
        </div>
      </div>

      <p v-if="wallError" class="photos__empty">{{ wallError }}</p>
      <p v-else-if="loading && !images.length" class="photos__empty">加载中…</p>
      <p v-else-if="!loading && !images.length" class="photos__empty">这里还是空的</p>

      <!-- 画廊模式 -->
      <div v-else-if="wallViewMode === 'grid'" class="wall">
        <figure v-for="(img, i) in images" :key="img.id" class="wall__cell" :style="cellStyle(img)">
          <img
            :src="img.thumb_url || img.url"
            :alt="img.orig_name"
            loading="lazy"
            decoding="async"
            @load="onImgLoad(img.id, $event)"
            @error="onImgFallback($event, img.url)"
            @click="openLightbox(i)"
          />
        </figure>
      </div>

      <!-- 列表模式 -->
      <div v-else class="wall-list card">
        <div v-for="(img, i) in images" :key="img.id" class="wall-row">
          <img
            :src="img.thumb_url || img.url"
            :alt="img.orig_name"
            class="wall-row__thumb"
            loading="lazy"
            decoding="async"
            @error="onImgFallback($event, img.url)"
            @click="openLightbox(i)"
          />
          <div class="wall-row__info" @click="openLightbox(i)">
            <span class="wall-row__name" :title="img.orig_name">{{ img.orig_name }}</span>
            <span class="mono muted">{{ fmtBytes(img.size) }} · {{ fmtTime(img.created_at) }} · {{ img.album_name }}</span>
          </div>
          <button class="btn btn--small" @click="copyText(absoluteUrl(img.url))"><Icon name="copy" :size="13" /> 复制链接</button>
        </div>
      </div>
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

    <!-- 灯箱 -->
    <transition name="fade">
      <div v-if="lightbox.open && current" class="lightbox" @click.self="lightbox.open = false">
        <button class="lightbox__close btn btn--ghost" @click="lightbox.open = false"><Icon name="close" /></button>
        <button class="lightbox__nav lightbox__nav--prev" @click="step(-1)"><Icon name="left" :size="22" /></button>
        <figure class="lightbox__stage">
          <img :src="current.url" :alt="current.orig_name" />
          <figcaption class="lightbox__caption">
            <span class="lightbox__name">{{ current.orig_name }}</span>
            <span class="mono muted">{{ fmtBytes(current.size) }} · {{ fmtTime(current.created_at) }} · {{ current.album_name }}</span>
            <span v-if="current.tags.length" class="lightbox__tags">
              <span v-for="t in current.tags" :key="t" class="lightbox__tag">
                <span class="lightbox__hash">#</span>{{ t }}
              </span>
            </span>
            <span class="lightbox__ops">
              <button class="btn btn--small" @click="copyText(absoluteUrl(current.url))"><Icon name="copy" :size="13" /> 复制链接</button>
              <template v-if="auth.user">
                <button class="btn btn--small" @click="openTagEdit"><Icon name="tag" :size="13" /> 标签</button>
                <button class="btn btn--small btn--danger" @click="openRemoveConfirm"><Icon name="trash" :size="13" /> 从墙上拿掉</button>
              </template>
            </span>
          </figcaption>
        </figure>
        <button class="lightbox__nav lightbox__nav--next" @click="step(1)"><Icon name="right" :size="22" /></button>
      </div>
    </transition>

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

    <!-- 编辑标签 -->
    <Modal v-if="admin.tagEditOpen" title="编辑标签" @close="admin.tagEditOpen = false">
      <input v-model="admin.tagEditValue" class="input" placeholder="逗号分隔; 清空即移除全部标签" autofocus @keyup.enter="doSetTags" />
      <template #footer>
        <button class="btn" @click="admin.tagEditOpen = false">取消</button>
        <button class="btn btn--primary" @click="doSetTags">保存</button>
      </template>
    </Modal>

    <!-- 拿掉确认 -->
    <Modal v-if="admin.removeConfirm" title="从墙上拿掉" @close="admin.removeConfirm = false">
      <p class="photos__confirm">把「{{ admin.targetImage?.orig_name }}」从图床拿掉? 只是删掉这条指向, 私有区的文件还在。</p>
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

.photos__drophint {
  margin: -12px 0 18px;
  font-size: 12.5px;
}

.photos__tags {
  display: flex;
  gap: 8px;
  flex-wrap: wrap;
  margin-bottom: 22px;
}

.photos__tagcount {
  margin-left: 4px;
  opacity: .6;
  font-size: 10px;
}

.photos__head {
  display: flex;
  align-items: baseline;
  gap: 14px;
  margin-bottom: 22px;
  flex-wrap: wrap;
}

.photos__admin {
  margin-left: auto;
  display: flex;
  gap: 10px;
  flex-wrap: wrap;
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

.wall-row__name {
  font-size: 14px;
  font-weight: 600;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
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

.album__count {
  color: var(--muted);
}

.album__del {
  align-self: center;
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
  background: var(--softer);
  cursor: zoom-in;
}

.wall__cell img {
  width: 100%;
  height: 100%;
  object-fit: cover;
  transition: transform .4s var(--ease-out), filter .4s var(--ease-out);
}

.wall__cell:hover img {
  transform: scale(1.03);
  filter: brightness(1.04);
}

.photos__more {
  display: flex;
  justify-content: center;
  padding: 28px 0;
}

/* 灯箱 */
.lightbox {
  position: fixed;
  inset: 0;
  z-index: 70;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 10px;
  padding: 40px 16px;
  background: rgba(17, 16, 15, .92);
}

.lightbox__stage {
  max-width: min(1100px, 86vw);
  max-height: 100%;
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 12px;
}

.lightbox__stage img {
  max-height: 72vh;
  max-width: 100%;
  object-fit: contain;
  box-shadow: 0 20px 60px rgba(0, 0, 0, .5);
}

.lightbox__caption {
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 8px;
  color: #d7d0c3;
  text-align: center;
}

.lightbox__name {
  font-size: 14px;
}

.lightbox__caption .muted {
  color: #8d8680;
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
