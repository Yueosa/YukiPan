// 全局多批次并发上传队列：支持在图床、私有存储、访客空间之间同时发起多个批次/文件夹上传，
// 3 路并发 worker 调度，切换页面不中断，支持单任务/全部取消与失败一键重试。
import { computed, reactive } from 'vue'
import { api } from './api'
import { xhrUpload } from './upload'
import { hashFile } from './hash'
import { syncRev, toast } from './store'

const CONCURRENCY = 3
const INSTANT_THRESHOLD = 1024 * 1024 // >= 1 MiB 先算 SHA-256 尝试秒传

let taskSeq = 0
let batchSeq = 0
let activeWorkers = 0

export const uploadQueue = reactive({
  tasks: [],
  drawerOpen: false,
})

const batchTrackers = new Map()

export const uploadQueueStats = {
  activeCount: computed(
    () =>
      uploadQueue.tasks.filter(
        (t) => t.status === 'queued' || t.status === 'hashing' || t.status === 'uploading',
      ).length,
  ),
  failedCount: computed(() => uploadQueue.tasks.filter((t) => t.status === 'failed').length),
  doneCount: computed(() => uploadQueue.tasks.filter((t) => t.status === 'done').length),
  totalCount: computed(() => uploadQueue.tasks.length),
  overallProgress: computed(() => {
    const active = uploadQueue.tasks.filter((t) => t.status !== 'canceled')
    if (active.length === 0) return 0
    const sum = active.reduce((acc, t) => acc + (t.status === 'done' ? 1 : t.progress), 0)
    return Math.min(1, sum / active.length)
  }),
}

export function openUploadDrawer() {
  uploadQueue.drawerOpen = true
}

export function closeUploadDrawer() {
  uploadQueue.drawerOpen = false
}

export function toggleUploadDrawer() {
  uploadQueue.drawerOpen = !uploadQueue.drawerOpen
}

function finalizeBatchIfDone(batchId) {
  const tracker = batchTrackers.get(batchId)
  if (!tracker) return
  tracker.remaining -= 1
  if (tracker.remaining > 0) return
  batchTrackers.delete(batchId)
  const { space, label, ok, deduped, failed, canceled, onDone } = tracker
  if (ok > 0 && space && space in syncRev) {
    syncRev[space] += 1
    syncRev.quota += 1
  }
  if (typeof onDone === 'function') {
    try {
      onDone({ ok, deduped, failed, canceled })
    } catch {
      // 回调异常不影响队列
    }
  }
  const parts = []
  if (ok > 0) parts.push(`成功 ${ok}${deduped > 0 ? `（秒传/去重 ${deduped}）` : ''}`)
  if (failed > 0) parts.push(`失败 ${failed}`)
  if (canceled > 0) parts.push(`取消 ${canceled}`)
  if (parts.length > 0) {
    toast(`${label}：${parts.join('，')}`, failed > 0 ? 'error' : 'info')
  }
}

function pump() {
  while (activeWorkers < CONCURRENCY) {
    const next = uploadQueue.tasks.find((t) => t.status === 'queued')
    if (!next) break
    runTask(next)
  }
}

async function runTask(task) {
  if (task.status !== 'queued') return
  activeWorkers += 1
  task.status = 'uploading'
  task.error = ''
  task.progress = 0
  task._canceled = false
  try {
    const result = await task._run(task)
    if (task._canceled) {
      task.status = 'canceled'
      const tr = batchTrackers.get(task.batchId)
      if (tr) tr.canceled += 1
    } else {
      task.status = 'done'
      task.progress = 1
      task.deduped = Boolean(result && result.deduped)
      task.result = result || null
      const tr = batchTrackers.get(task.batchId)
      if (tr) {
        tr.ok += 1
        if (task.deduped) tr.deduped += 1
      }
      if (task.space && task.space in syncRev) {
        syncRev[task.space] += 1
      }
    }
  } catch (e) {
    if (task._canceled || (e && e.message === '已取消')) {
      task.status = 'canceled'
      task.error = ''
      const tr = batchTrackers.get(task.batchId)
      if (tr) tr.canceled += 1
    } else {
      task.status = 'failed'
      task.error = (e && e.message) || '上传失败'
      const tr = batchTrackers.get(task.batchId)
      if (tr) tr.failed += 1
    }
  } finally {
    task._abort = null
    activeWorkers -= 1
    finalizeBatchIfDone(task.batchId)
    pump()
  }
}

/**
 * 批量入队上传任务（非阻塞，支持同时追加多个批次）。
 * items: Array<{ label, targetLabel, size, run: (task) => Promise<{ deduped? }> }>
 */
export function enqueueUploadBatch({ space, label, items, onDone, openDrawer = true }) {
  if (!items || items.length === 0) return 0
  const batchId = ++batchSeq
  batchTrackers.set(batchId, {
    space,
    label: label || '批量上传',
    remaining: items.length,
    ok: 0,
    deduped: 0,
    failed: 0,
    canceled: 0,
    onDone,
  })
  // 保持队列精简：最多保留 200 条历史已完成记录
  if (uploadQueue.tasks.length > 200) {
    for (let i = uploadQueue.tasks.length - 1; i >= 0 && uploadQueue.tasks.length > 200; i--) {
      if (uploadQueue.tasks[i].status === 'done' || uploadQueue.tasks[i].status === 'canceled') {
        uploadQueue.tasks.splice(i, 1)
      }
    }
  }
  for (const item of items) {
    uploadQueue.tasks.unshift({
      id: ++taskSeq,
      batchId,
      space,
      label: item.label,
      targetLabel: item.targetLabel || '',
      size: item.size || 0,
      status: 'queued',
      progress: 0,
      deduped: false,
      error: '',
      result: null,
      _run: item.run,
      _abort: null,
      _canceled: false,
    })
  }
  if (openDrawer) uploadQueue.drawerOpen = true
  pump()
  return batchId
}

export function cancelUploadTask(id) {
  const t = uploadQueue.tasks.find((x) => x.id === id)
  if (!t) return
  if (t.status === 'queued') {
    t._canceled = true
    t.status = 'canceled'
    const tr = batchTrackers.get(t.batchId)
    if (tr) tr.canceled += 1
    finalizeBatchIfDone(t.batchId)
  } else if (t.status === 'hashing' || t.status === 'uploading') {
    t._canceled = true
    if (t._abort) t._abort()
  }
}

export function cancelAllUploads() {
  for (const t of [...uploadQueue.tasks]) {
    if (t.status === 'queued' || t.status === 'hashing' || t.status === 'uploading') {
      cancelUploadTask(t.id)
    }
  }
}

export function retryUploadTask(id) {
  const t = uploadQueue.tasks.find((x) => x.id === id)
  if (!t || (t.status !== 'failed' && t.status !== 'canceled')) return
  const newBatchId = ++batchSeq
  batchTrackers.set(newBatchId, {
    space: t.space,
    label: `重试 ${t.label}`,
    remaining: 1,
    ok: 0,
    deduped: 0,
    failed: 0,
    canceled: 0,
  })
  t.batchId = newBatchId
  t.status = 'queued'
  t.progress = 0
  t.error = ''
  t.deduped = false
  t._canceled = false
  pump()
}

export function retryAllFailedUploads() {
  const failed = uploadQueue.tasks.filter((t) => t.status === 'failed')
  if (failed.length === 0) return
  const newBatchId = ++batchSeq
  batchTrackers.set(newBatchId, {
    space: failed[0].space,
    label: `重试 ${failed.length} 个失败任务`,
    remaining: failed.length,
    ok: 0,
    deduped: 0,
    failed: 0,
    canceled: 0,
  })
  for (const t of failed) {
    t.batchId = newBatchId
    t.status = 'queued'
    t.progress = 0
    t.error = ''
    t.deduped = false
    t._canceled = false
  }
  pump()
}

export function clearFinishedUploads() {
  for (let i = uploadQueue.tasks.length - 1; i >= 0; i--) {
    const st = uploadQueue.tasks[i].status
    if (st === 'done' || st === 'canceled') {
      uploadQueue.tasks.splice(i, 1)
    }
  }
}

// ---------- 三个空间的标准上传执行器 ----------

export function makePrivateUploadRunner(file, targetDir, finalName, precomputedSha256 = '') {
  return async (task) => {
    let sha = precomputedSha256
    if (!sha && file.size >= INSTANT_THRESHOLD) {
      task.status = 'hashing'
      sha = await hashFile(file)
      if (task._canceled) throw new Error('已取消')
    }
    if (sha) {
      task.status = 'uploading'
      task.progress = 0.25
      try {
        const res = await api.post('/api/fs/instant', {
          path: targetDir,
          name: finalName,
          sha256: sha,
          size: file.size,
        })
        task.progress = 1
        return { ...res, deduped: true }
      } catch (e) {
        if (e.status !== 404) throw e
      }
    }
    if (task._canceled) throw new Error('已取消')
    task.status = 'uploading'
    const params = new URLSearchParams({ path: targetDir })
    if (sha) params.set('sha256', sha)
    const { promise, abort } = xhrUpload(`/api/fs/upload?${params.toString()}`, file, {
      filename: finalName,
      onProgress: (loaded, total) => {
        if (total > 0) task.progress = Math.min(0.99, loaded / total)
      },
    })
    task._abort = abort
    return await promise
  }
}

export function makePhotoUploadRunner(
  file,
  { albumId, tags = [], title = '', description = '', finalName, precomputedSha256 = '' },
) {
  return async (task) => {
    let sha = precomputedSha256
    if (!sha && file.size >= INSTANT_THRESHOLD) {
      task.status = 'hashing'
      sha = await hashFile(file)
      if (task._canceled) throw new Error('已取消')
    }
    if (sha) {
      task.status = 'uploading'
      task.progress = 0.25
      try {
        const res = await api.post('/api/images/instant', {
          name: finalName || file.name,
          sha256: sha,
          size: file.size,
          album_id: albumId || undefined,
          tags: tags.length ? tags : undefined,
          title: title || undefined,
          description: description || undefined,
        })
        task.progress = 1
        return { ...res, deduped: true }
      } catch (e) {
        if (e.status !== 404) throw e
      }
    }
    if (task._canceled) throw new Error('已取消')
    task.status = 'uploading'
    const fields = {}
    if (albumId) fields.album_id = albumId
    if (tags.length) fields.tags = JSON.stringify(tags)
    if (title) fields.title = title
    if (description) fields.description = description
    const { promise, abort } = xhrUpload('/api/images/upload', file, {
      filename: finalName || file.name,
      fields,
      onProgress: (loaded, total) => {
        if (total > 0) task.progress = Math.min(0.99, loaded / total)
      },
    })
    task._abort = abort
    return await promise
  }
}

export function makeGuestUploadRunner(
  file,
  { admin = false, guestKey = '', keyId = '', newKeyTtl = '', newKeyNote = '', finalName },
) {
  return async (task) => {
    if (task._canceled) throw new Error('已取消')
    task.status = 'uploading'
    const url = admin ? '/api/guest/admin-upload' : '/api/guest/upload'
    const fields = {}
    const headers = {}
    if (admin) {
      if (keyId) fields.key_id = keyId
      else if (newKeyTtl) {
        fields.new_key_ttl = newKeyTtl
        if (newKeyNote) fields.new_key_note = newKeyNote
      }
    } else if (guestKey) {
      headers['X-Guest-Key'] = guestKey
    }
    const { promise, abort } = xhrUpload(url, file, {
      filename: finalName || file.name,
      fields,
      headers,
      skipAuthRedirect: !admin,
      onProgress: (loaded, total) => {
        if (total > 0) task.progress = Math.min(0.99, loaded / total)
      },
    })
    task._abort = abort
    return await promise
  }
}
