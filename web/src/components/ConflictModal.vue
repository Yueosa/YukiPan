<script setup>
import { computed, reactive, watch } from 'vue'
import Modal from './Modal.vue'
import Icon from './Icon.vue'
import { validateFolderName } from '../folder'

/**
 * 上传前冲突与重复内容确认弹窗（私有存储 / 公开图床共用）：
 * 1. 同名目录 / 同名相册 -> 必须手动修改名称后方可继续
 * 2. 同名文件 -> 可选「自动改名上传」或「取消上传重名文件（跳过）」
 * 3. 云端已存在相同内容的文件（SHA-256 一致）-> 列出已存在位置，可选「跳过」或「仍然上传（秒传复用）」
 */
const props = defineProps({
  open: { type: Boolean, default: false },
  kindLabel: { type: String, default: '目录' }, // '目录' | '相册'
  totalFiles: { type: Number, default: 0 },
  /** [{ original: string, existingNames: Set<string> }] */
  dirConflicts: { type: Array, default: () => [] },
  /** [{ key: string, relPath: string, name: string, renamedPreview: string }] */
  nameConflicts: { type: Array, default: () => [] },
  /** [{ key: string, relPath: string, name: string, locations: string, alsoNameConflict?: boolean }] */
  contentDuplicates: { type: Array, default: () => [] },
})

const emit = defineEmits(['cancel', 'confirm'])

const state = reactive({
  dirRenames: {}, // original -> newName
  namePolicy: 'rename', // 'rename' | 'skip'
  contentPolicy: 'skip', // 'skip' | 'upload'
})

watch(
  () => props.open,
  (isOpen) => {
    if (!isOpen) return
    const next = {}
    for (const d of props.dirConflicts) {
      next[d.original] = ''
    }
    state.dirRenames = next
    state.namePolicy = 'rename'
    state.contentPolicy = 'skip'
  },
  { immediate: true },
)

const dirErrors = computed(() => {
  const errs = {}
  const chosen = new Map()
  for (const d of props.dirConflicts) {
    const val = (state.dirRenames[d.original] || '').trim()
    const baseErr = validateFolderName(val)
    if (baseErr) {
      errs[d.original] = `请手动输入新的${props.kindLabel}名（${baseErr}）`
      continue
    }
    if (val === d.original || (d.existingNames && d.existingNames.has(val))) {
      errs[d.original] = `云端已存在同名${props.kindLabel}「${val}」，请换一个名字`
      continue
    }
    if (chosen.has(val)) {
      errs[d.original] = `与本批另一个目标${props.kindLabel}名重复`
      continue
    }
    chosen.set(val, d.original)
  }
  return errs
})

const canConfirm = computed(() => summary.value.willUpload === 0 || Object.keys(dirErrors.value).length === 0)

const summary = computed(() => {
  const skippedKeys = new Set()
  if (state.namePolicy === 'skip') {
    for (const n of props.nameConflicts) skippedKeys.add(n.key)
  }
  if (state.contentPolicy === 'skip') {
    for (const c of props.contentDuplicates) skippedKeys.add(c.key)
  }
  const willUpload = Math.max(0, props.totalFiles - skippedKeys.size)
  return { willUpload, skipped: skippedKeys.size }
})

function onConfirm() {
  if (!canConfirm.value) return
  const dirRenames = {}
  for (const d of props.dirConflicts) {
    dirRenames[d.original] = (state.dirRenames[d.original] || '').trim()
  }
  emit('confirm', {
    dirRenames,
    namePolicy: state.namePolicy,
    contentPolicy: state.contentPolicy,
  })
}
</script>

<template>
  <Modal v-if="open" title="上传前提醒" wide @close="emit('cancel')">
    <div class="conflict">
      <!-- 1. 同名目录/相册: 必须手动改名 -->
      <section v-if="dirConflicts.length" class="conflict__sec">
        <div class="conflict__head">
          <Icon name="alert" class="conflict__warn" />
          <strong>云端已存在同名{{ kindLabel }}（必须手动改名）</strong>
        </div>
        <p class="conflict__desc muted">
          为避免与已有{{ kindLabel }}混淆，请为以下{{ kindLabel }}输入新的云端名称后继续：
        </p>
        <div v-for="d in dirConflicts" :key="d.original" class="conflict__dirrow">
          <div class="conflict__dirold mono">
            原{{ kindLabel }}名：<strong>{{ d.original }}</strong>
          </div>
          <input
            v-model="state.dirRenames[d.original]"
            class="input"
            :placeholder="`输入新的${kindLabel}名（例如 ${d.original}_2）`"
            @keyup.enter="onConfirm"
          />
          <p v-if="dirErrors[d.original]" class="conflict__err">{{ dirErrors[d.original] }}</p>
        </div>
      </section>

      <!-- 2. 同名文件: 自动改名上传 或 取消上传重名文件 -->
      <section v-if="nameConflicts.length" class="conflict__sec">
        <div class="conflict__head">
          <Icon name="alert" class="conflict__warn" />
          <strong>发现 {{ nameConflicts.length }} 个同名文件</strong>
        </div>
        <div class="conflict__choices">
          <label class="conflict__choice" :class="{ 'conflict__choice--on': state.namePolicy === 'rename' }">
            <input v-model="state.namePolicy" type="radio" value="rename" />
            <span>
              <strong>自动改名上传</strong>
              <small class="muted">自动追加编号后缀（如 photo (1).jpg），保留云端已有文件</small>
            </span>
          </label>
          <label class="conflict__choice" :class="{ 'conflict__choice--on': state.namePolicy === 'skip' }">
            <input v-model="state.namePolicy" type="radio" value="skip" />
            <span>
              <strong>取消上传重名文件</strong>
              <small class="muted">跳过以下重名文件，仅上传其余不冲突的文件</small>
            </span>
          </label>
        </div>
        <ul class="conflict__list mono">
          <li v-for="item in nameConflicts" :key="item.key" class="conflict__item">
            <span class="conflict__path" :title="item.relPath">{{ item.relPath }}</span>
            <span v-if="state.namePolicy === 'rename'" class="conflict__arrow">→ {{ item.renamedPreview }}</span>
            <span v-else class="conflict__tag">将跳过</span>
          </li>
        </ul>
      </section>

      <!-- 3. 云端已存在相同内容的文件 (SHA-256 命中) -->
      <section v-if="contentDuplicates.length" class="conflict__sec">
        <div class="conflict__head">
          <Icon name="alert" class="conflict__info" />
          <strong>云端已存在 {{ contentDuplicates.length }} 个内容完全相同的文件</strong>
        </div>
        <p class="conflict__desc muted">
          根据文件 SHA-256 校验，这些文件已在你的云端存储中存在（即使文件名不同）：
        </p>
        <div class="conflict__choices">
          <label class="conflict__choice" :class="{ 'conflict__choice--on': state.contentPolicy === 'skip' }">
            <input v-model="state.contentPolicy" type="radio" value="skip" />
            <span>
              <strong>跳过已存在的文件</strong>
              <small class="muted">不再重复添加到目标位置</small>
            </span>
          </label>
          <label class="conflict__choice" :class="{ 'conflict__choice--on': state.contentPolicy === 'upload' }">
            <input v-model="state.contentPolicy" type="radio" value="upload" />
            <span>
              <strong>仍然继续上传</strong>
              <small class="muted">将自动走秒传复用已有磁盘块，不占额外磁盘空间</small>
            </span>
          </label>
        </div>
        <ul class="conflict__list mono">
          <li v-for="item in contentDuplicates" :key="item.key" class="conflict__item conflict__item--col">
            <span class="conflict__path" :title="item.relPath">{{ item.relPath }}</span>
            <span class="conflict__loc">{{ item.locations }}</span>
          </li>
        </ul>
      </section>
    </div>

    <template #footer>
      <span class="conflict__foot-stat mono muted">
        共 {{ totalFiles }} 个 · 将上传 {{ summary.willUpload }} 个<template v-if="summary.skipped"> · 跳过 {{ summary.skipped }} 个</template>
      </span>
      <button class="btn" @click="emit('cancel')">取消全部</button>
      <button class="btn btn--primary" :disabled="!canConfirm" @click="onConfirm">
        {{ summary.willUpload > 0 ? `继续上传 (${summary.willUpload})` : '全部跳过并关闭' }}
      </button>
    </template>
  </Modal>
</template>

<style scoped>
.conflict {
  display: flex;
  flex-direction: column;
  gap: 18px;
  max-height: 62vh;
  overflow-y: auto;
  padding-right: 2px;
}

.conflict__sec {
  display: flex;
  flex-direction: column;
  gap: 10px;
  padding-bottom: 14px;
  border-bottom: 1px solid var(--softer);
}

.conflict__sec:last-child {
  padding-bottom: 0;
  border-bottom: 0;
}

.conflict__head {
  display: flex;
  align-items: center;
  gap: 8px;
  font-size: 14px;
}

.conflict__warn {
  color: var(--red);
  flex: none;
}

.conflict__info {
  color: var(--blue);
  flex: none;
}

.conflict__desc {
  font-size: 13px;
  line-height: 1.5;
}

.conflict__dirrow {
  display: flex;
  flex-direction: column;
  gap: 6px;
  padding: 10px 12px;
  background: var(--paper);
  border: 1px solid var(--softer);
}

.conflict__dirold {
  color: var(--muted);
}

.conflict__dirold strong {
  color: var(--ink);
}

.conflict__err {
  font-size: 12px;
  color: var(--red);
}

.conflict__choices {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
  gap: 8px;
}

.conflict__choice {
  display: flex;
  align-items: flex-start;
  gap: 8px;
  padding: 9px 11px;
  border: 1px solid var(--soft);
  background: var(--paper);
  cursor: pointer;
  font-size: 13px;
  transition: border-color .2s, background .2s;
}

.conflict__choice--on {
  border-color: var(--ink);
  background: var(--paper-raised);
}

.conflict__choice input {
  margin-top: 2px;
  accent-color: var(--red);
}

.conflict__choice span {
  display: flex;
  flex-direction: column;
  gap: 2px;
}

.conflict__choice small {
  font-size: 11.5px;
  line-height: 1.4;
}

.conflict__list {
  max-height: 160px;
  overflow-y: auto;
  border: 1px solid var(--softer);
  background: var(--paper);
  padding: 4px 10px;
}

.conflict__item {
  display: flex;
  align-items: baseline;
  justify-content: space-between;
  gap: 10px;
  padding: 5px 0;
  border-bottom: 1px solid var(--softer);
}

.conflict__item:last-child {
  border-bottom: 0;
}

.conflict__item--col {
  flex-direction: column;
  gap: 2px;
}

.conflict__path {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  color: var(--ink);
}

.conflict__arrow {
  color: var(--blue);
  flex: none;
}

.conflict__tag {
  color: var(--red);
  flex: none;
}

.conflict__loc {
  color: var(--muted);
  word-break: break-all;
}

.conflict__foot-stat {
  margin-right: auto;
}
</style>
