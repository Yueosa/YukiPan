// 文件夹提取（input webkitdirectory / 拖拽递归遍历）、重名自动改名与批量哈希查重工具。
import { api } from './api'

const IGNORED_NAMES = new Set(['.DS_Store', 'Thumbs.db', 'desktop.ini'])

function splitRelPath(raw) {
  const clean = String(raw || '').replace(/\\/g, '/').replace(/^\/+|\/+$/g, '')
  const parts = clean.split('/').filter(Boolean)
  if (!parts.length) return { relDir: '', name: '', rootFolder: '' }
  const name = parts[parts.length - 1]
  const relDir = parts.slice(0, -1).join('/')
  const rootFolder = parts.length > 1 ? parts[0] : ''
  return { relDir, name, rootFolder }
}

/**
 * 从 <input type="file"> (普通多选或 webkitdirectory) 解析待上传条目。
 * 返回 { isFolder, rootFolders, items: [{ file, relPath, relDir, name, rootFolder }] }
 */
export function extractFromInput(fileList) {
  const items = []
  const rootSet = new Set()
  for (const file of Array.from(fileList || [])) {
    if (IGNORED_NAMES.has(file.name)) continue
    const raw = file.webkitRelativePath || file.name
    const { relDir, name, rootFolder } = splitRelPath(raw)
    if (!name) continue
    if (rootFolder) rootSet.add(rootFolder)
    items.push({
      file,
      relPath: relDir ? `${relDir}/${name}` : name,
      relDir,
      name,
      rootFolder,
    })
  }
  return {
    isFolder: rootSet.size > 0,
    rootFolders: Array.from(rootSet),
    items,
  }
}

function readAllDirectoryEntries(reader) {
  return new Promise((resolve, reject) => {
    const all = []
    function next() {
      reader.readEntries(
        (batch) => {
          if (!batch.length) resolve(all)
          else {
            all.push(...batch)
            next()
          }
        },
        reject,
      )
    }
    next()
  })
}

function entryToFile(fileEntry) {
  return new Promise((resolve, reject) => fileEntry.file(resolve, reject))
}

async function walkEntry(entry, prefix, items, rootSet, topDir) {
  if (!entry) return
  if (entry.isFile) {
    if (IGNORED_NAMES.has(entry.name)) return
    const file = await entryToFile(entry)
    const relDir = prefix
    const relPath = relDir ? `${relDir}/${entry.name}` : entry.name
    items.push({
      file,
      relPath,
      relDir,
      name: entry.name,
      rootFolder: topDir || '',
    })
  } else if (entry.isDirectory) {
    const nextTop = topDir || entry.name
    rootSet.add(nextTop)
    const nextPrefix = prefix ? `${prefix}/${entry.name}` : entry.name
    const reader = entry.createReader()
    const children = await readAllDirectoryEntries(reader)
    for (const child of children) {
      await walkEntry(child, nextPrefix, items, rootSet, nextTop)
    }
  }
}

/**
 * 从拖拽事件的 DataTransfer 递归解析文件与目录（兼容无 webkitGetAsEntry 的环境）。
 */
export async function extractFromDrop(dataTransfer) {
  const dtItems = Array.from(dataTransfer?.items || [])
  const entries = dtItems
    .map((it) => (typeof it.webkitGetAsEntry === 'function' ? it.webkitGetAsEntry() : null))
    .filter(Boolean)

  if (!entries.length) {
    return extractFromInput(dataTransfer?.files || [])
  }

  const items = []
  const rootSet = new Set()
  for (const entry of entries) {
    await walkEntry(entry, '', items, rootSet, '')
  }
  return {
    isFolder: rootSet.size > 0,
    rootFolders: Array.from(rootSet),
    items,
  }
}

/**
 * 校验云端目录名/相册名是否合法。返回错误提示字符串，合法返回 ''。
 */
export function validateFolderName(name) {
  const trimmed = (name || '').trim()
  if (!trimmed) return '名称不能为空'
  if (trimmed === '.' || trimmed === '..') return '名称不能为 . 或 ..'
  if (/[\\/]/.test(trimmed)) return '名称不能包含 / 或 \\'
  if (/[\x00-\x1f]/.test(trimmed)) return '名称不能包含控制字符'
  return ''
}

function truncateUtf8(str, maxBytes) {
  const enc = new TextEncoder()
  if (enc.encode(str).length <= maxBytes) return str
  let out = ''
  let bytes = 0
  for (const ch of str) {
    const len = enc.encode(ch).length
    if (bytes + len > maxBytes) break
    out += ch
    bytes += len
  }
  return out
}

/**
 * 生成不与 existingSet 冲突的自动改名（如 photo.jpg -> photo (1).jpg），
 * 同时保证结果不超过 255 UTF-8 字节并写入 existingSet 防同批撞名。
 */
export function makeUniqueName(name, existingSet) {
  if (!existingSet.has(name)) {
    existingSet.add(name)
    return name
  }
  const dot = name.lastIndexOf('.')
  const hasExt = dot > 0 && dot < name.length - 1
  const stem = hasExt ? name.slice(0, dot) : name
  const ext = hasExt ? name.slice(dot) : ''
  const enc = new TextEncoder()
  let n = 1
  while (true) {
    const suffix = ` (${n})${ext}`
    const maxStem = Math.max(1, 255 - enc.encode(suffix).length)
    const candidate = `${truncateUtf8(stem, maxStem)}${suffix}`
    if (!existingSet.has(candidate)) {
      existingSet.add(candidate)
      return candidate
    }
    n++
  }
}

/**
 * 替换条目的顶层文件夹名（用于同名目录手动改名后重映射路径）。
 */
export function remapRootFolder(item, renameMap) {
  if (!item.rootFolder) return item
  const mapped = renameMap[item.rootFolder]
  if (!mapped || mapped === item.rootFolder) return item
  const segs = item.relDir.split('/')
  segs[0] = mapped
  const relDir = segs.join('/')
  return {
    ...item,
    rootFolder: mapped,
    relDir,
    relPath: `${relDir}/${item.name}`,
  }
}

/**
 * 批量查询 SHA-256 在云端是否已存在（私有存储 + 图床）。
 * 按 500 条分片请求；若对接旧版后端返回 404 则平滑降级为空映射。
 */
export async function checkBlobsInBatches(hashes) {
  const unique = Array.from(new Set(hashes.filter(Boolean)))
  const matches = {}
  const CHUNK = 500
  for (let i = 0; i < unique.length; i += CHUNK) {
    const slice = unique.slice(i, i + CHUNK)
    try {
      const resp = await api.post('/api/blobs/check', { hashes: slice })
      if (resp && resp.matches) {
        Object.assign(matches, resp.matches)
      }
    } catch (e) {
      if (e.status === 404) return matches
      if (e.status === 401) throw e
      return matches
    }
  }
  return matches
}

/**
 * 格式化云端已存在位置的可读文案。
 */
export function formatExistingLocations(info) {
  if (!info) return ''
  const parts = []
  if (info.private_paths?.length) {
    const list = info.private_paths.slice(0, 2).join('、')
    const more = info.private_paths.length > 2 ? ` 等 ${info.private_paths.length} 处` : ''
    parts.push(`私有：${list}${more}`)
  }
  if (info.images?.length) {
    const list = info.images
      .slice(0, 2)
      .map((x) => `「${x.album_name}」/${x.orig_name}`)
      .join('、')
    const more = info.images.length > 2 ? ` 等 ${info.images.length} 张` : ''
    parts.push(`图床：${list}${more}`)
  }
  return parts.join('；')
}
