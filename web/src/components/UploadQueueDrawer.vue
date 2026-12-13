<script setup>
import { computed } from 'vue'
import {
  uploadQueue,
  uploadQueueStats,
  closeUploadDrawer,
  cancelUploadTask,
  cancelAllUploads,
  retryUploadTask,
  retryAllFailedUploads,
  clearFinishedUploads,
} from '../uploadQueue'
import { fmtBytes } from '../format'
import Icon from './Icon.vue'

const spaceLabels = {
  files: '私有存储',
  photos: '公开图床',
  guest: '访客空间',
}

const statusText = (t) => {
  switch (t.status) {
    case 'queued':
      return '排队中'
    case 'hashing':
      return '校验哈希'
    case 'uploading':
      return `${Math.round(t.progress * 100)}%`
    case 'done':
      return t.deduped ? '秒传完成' : '已完成'
    case 'failed':
      return t.error || '上传失败'
    case 'canceled':
      return '已取消'
    default:
      return ''
  }
}

const hasActive = computed(() => uploadQueueStats.activeCount.value > 0)
const hasFailed = computed(() => uploadQueueStats.failedCount.value > 0)
const hasFinished = computed(() =>
  uploadQueue.tasks.some((t) => t.status === 'done' || t.status === 'canceled'),
)
</script>

<template>
  <transition name="fade">
    <aside v-if="uploadQueue.drawerOpen" class="uq-drawer card" aria-label="上传队列">
      <header class="uq-head">
        <div class="uq-head__title">
          <Icon name="upload" :size="15" />
          <strong>上传队列</strong>
          <span class="mono uq-head__count">
            {{ uploadQueueStats.activeCount.value > 0 ? `进行中 ${uploadQueueStats.activeCount.value}` : `共 ${uploadQueueStats.totalCount.value}` }}
          </span>
        </div>
        <button class="btn btn--ghost btn--small" @click="closeUploadDrawer" aria-label="收起队列">
          <Icon name="close" :size="14" />
        </button>
      </header>

      <div v-if="hasActive" class="uq-progress">
        <div class="uq-progress__bar" :style="{ width: `${Math.round(uploadQueueStats.overallProgress.value * 100)}%` }" />
      </div>

      <div class="uq-toolbar">
        <button v-if="hasFailed" class="btn btn--ghost btn--small" @click="retryAllFailedUploads">
          <Icon name="refresh" :size="13" />
          重试失败 ({{ uploadQueueStats.failedCount.value }})
        </button>
        <button v-if="hasActive" class="btn btn--ghost btn--small" @click="cancelAllUploads">
          取消全部
        </button>
        <button v-if="hasFinished" class="btn btn--ghost btn--small" @click="clearFinishedUploads">
          清空已完成
        </button>
      </div>

      <div v-if="uploadQueue.tasks.length === 0" class="uq-empty mono">
        当前没有上传任务
      </div>

      <ul v-else class="uq-list">
        <li v-for="t in uploadQueue.tasks" :key="t.id" class="uq-item" :class="`uq-item--${t.status}`">
          <div class="uq-item__top">
            <span class="uq-item__name" :title="t.label">{{ t.label }}</span>
            <div class="uq-item__actions">
              <button
                v-if="t.status === 'failed' || t.status === 'canceled'"
                class="uq-icon-btn"
                title="重试"
                @click="retryUploadTask(t.id)"
              >
                <Icon name="refresh" :size="13" />
              </button>
              <button
                v-if="t.status === 'queued' || t.status === 'hashing' || t.status === 'uploading'"
                class="uq-icon-btn"
                title="取消"
                @click="cancelUploadTask(t.id)"
              >
                <Icon name="close" :size="13" />
              </button>
            </div>
          </div>
          <div class="uq-item__meta mono">
            <span>{{ spaceLabels[t.space] || t.space }}<template v-if="t.targetLabel"> · {{ t.targetLabel }}</template></span>
            <span>{{ fmtBytes(t.size) }}</span>
          </div>
          <div v-if="t.status === 'uploading' || t.status === 'hashing'" class="uq-item__bar">
            <div
              class="uq-item__fill"
              :class="{ 'uq-item__fill--pulse': t.status === 'hashing' }"
              :style="{ width: t.status === 'hashing' ? '35%' : `${Math.max(4, Math.round(t.progress * 100))}%` }"
            />
          </div>
          <div class="uq-item__status mono" :class="{ 'uq-item__status--err': t.status === 'failed', 'uq-item__status--ok': t.status === 'done' }">
            {{ statusText(t) }}
          </div>
        </li>
      </ul>
    </aside>
  </transition>
</template>

<style scoped>
.uq-drawer {
  position: fixed;
  right: 20px;
  bottom: 20px;
  z-index: 55;
  width: min(400px, calc(100vw - 24px));
  max-height: min(520px, 72vh);
  display: flex;
  flex-direction: column;
  overflow: hidden;
  box-shadow: 0 18px 48px rgba(24, 23, 18, .22);
}

.uq-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 12px 14px;
  border-bottom: 1px solid var(--softer);
}

.uq-head__title {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-size: 14px;
}

.uq-head__count {
  font-size: 11.5px;
  color: var(--muted);
}

.uq-progress {
  height: 3px;
  background: var(--softer);
}

.uq-progress__bar {
  height: 100%;
  background: var(--red);
  transition: width .2s ease;
}

.uq-toolbar {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  padding: 8px 12px;
  border-bottom: 1px solid var(--softer);
  background: rgba(24, 23, 18, .02);
}

.uq-empty {
  padding: 28px 16px;
  text-align: center;
  color: var(--muted);
}

.uq-list {
  list-style: none;
  margin: 0;
  padding: 6px 12px 12px;
  overflow-y: auto;
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.uq-item {
  padding: 9px 10px;
  border: 1px solid var(--softer);
  border-radius: 8px;
  background: var(--paper);
  display: flex;
  flex-direction: column;
  gap: 4px;
}

.uq-item--failed {
  border-color: rgba(201, 42, 42, .35);
}

.uq-item__top {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.uq-item__name {
  font-size: 13px;
  font-weight: 600;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.uq-item__actions {
  display: inline-flex;
  gap: 4px;
  flex: none;
}

.uq-icon-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 24px;
  height: 24px;
  border: 1px solid var(--soft);
  border-radius: 6px;
  background: var(--paper-raised);
  color: var(--ink);
  cursor: pointer;
}

.uq-icon-btn:hover {
  border-color: var(--red);
  color: var(--red);
}

.uq-item__meta {
  display: flex;
  justify-content: space-between;
  gap: 8px;
  font-size: 11px;
  color: var(--muted);
}

.uq-item__bar {
  height: 4px;
  border-radius: 999px;
  background: var(--softer);
  overflow: hidden;
  margin-top: 2px;
}

.uq-item__fill {
  height: 100%;
  background: var(--red);
  transition: width .15s linear;
}

.uq-item__fill--pulse {
  opacity: .65;
}

.uq-item__status {
  font-size: 11.5px;
  color: var(--muted);
  word-break: break-all;
}

.uq-item__status--err {
  color: var(--red);
}

.uq-item__status--ok {
  color: #2f7d4d;
}

@media (max-width: 720px) {
  .uq-drawer {
    right: 12px;
    bottom: 12px;
  }
}
</style>
