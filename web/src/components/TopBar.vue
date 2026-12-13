<script setup>
import { useRouter } from 'vue-router'
import { auth, ui, sse, logout } from '../store'
import { uploadQueue, uploadQueueStats, toggleUploadDrawer } from '../uploadQueue'
import Icon from './Icon.vue'

const router = useRouter()

async function onLogout() {
  await logout()
  ui.accountModalOpen = false
  const r = router.currentRoute.value
  if (r.meta && !r.meta.public) {
    router.push('/login')
  }
}
</script>

<template>
  <header class="topbar">
    <router-link to="/" class="topbar__brand">
      <img src="/favicon.jpg" alt="YukiPan" class="topbar__logo" />
      <span>YukiPan</span>
    </router-link>
    <nav class="topbar__nav">
      <router-link to="/photos" class="topbar__link" active-class="topbar__link--active">图床</router-link>
      <router-link to="/files" class="topbar__link" active-class="topbar__link--active">文件</router-link>
      <router-link to="/guest" class="topbar__link" active-class="topbar__link--active">访客</router-link>
    </nav>
    <div class="topbar__side mono">
      <button
        v-if="uploadQueue.tasks.length > 0"
        class="topbar__queue"
        :class="{
          'topbar__queue--active': uploadQueueStats.activeCount.value > 0,
          'topbar__queue--err': uploadQueueStats.failedCount.value > 0 && uploadQueueStats.activeCount.value === 0,
        }"
        title="查看上传队列"
        @click="toggleUploadDrawer"
      >
        <Icon name="upload" :size="13" />
        <span v-if="uploadQueueStats.activeCount.value > 0">
          {{ uploadQueueStats.activeCount.value }} · {{ Math.round(uploadQueueStats.overallProgress.value * 100) }}%
        </span>
        <span v-else-if="uploadQueueStats.failedCount.value > 0">
          失败 {{ uploadQueueStats.failedCount.value }}
        </span>
        <span v-else>队列 {{ uploadQueue.tasks.length }}</span>
      </button>

      <template v-if="auth.user">
        <button class="topbar__pill" title="账号、空间配额与连接测速" @click="ui.accountModalOpen = true">
          <span
            class="topbar__dot"
            :class="`topbar__dot--${sse.status}`"
            :title="sse.status === 'connected' ? '实时同步已连接' : '实时同步连接中'"
          />
          <img src="/favicon.jpg" alt="" class="topbar__avatar" />
          <span class="topbar__user" :title="auth.user.username">{{ auth.user.username }}</span>
        </button>
        <button class="topbar__action" @click="onLogout">退出</button>
      </template>
      <router-link v-else-if="$route.path !== '/login'" to="/login" class="topbar__action">登录</router-link>
    </div>
  </header>
</template>

<style scoped>
.topbar {
  position: sticky;
  top: 0;
  z-index: 40;
  display: grid;
  grid-template-columns: 1fr auto 1fr;
  align-items: center;
  gap: 12px;
  padding: 0 3vw;
  height: var(--topbar-height);
  border-bottom: 1px solid var(--soft);
  background: rgba(243, 239, 231, .9);
  backdrop-filter: blur(10px);
}

.topbar__brand {
  display: inline-flex;
  align-items: center;
  gap: 9px;
  justify-self: start;
  font: 900 1.25rem var(--font-display);
  letter-spacing: -.04em;
  transition: color .25s var(--ease-out);
}

.topbar__logo {
  width: 26px;
  height: 26px;
  border-radius: 50%;
  object-fit: cover;
  border: 1px solid var(--soft);
}

.topbar__brand:hover {
  color: var(--red);
}

.topbar__nav {
  display: flex;
  gap: 8px;
}

.topbar__link {
  position: relative;
  padding: 6px 12px;
  border-radius: 6px;
  font-size: 13.5px;
  color: var(--muted);
  transition: color .2s var(--ease-out), background .2s var(--ease-out);
}

.topbar__link:hover {
  color: var(--ink);
  background: rgba(24, 23, 18, .04);
}

.topbar__link--active {
  color: var(--ink);
  font-weight: 700;
}

.topbar__link--active::after {
  content: '';
  position: absolute;
  left: 22%;
  right: 22%;
  bottom: 0;
  height: 2px;
  border-radius: 2px;
  background: var(--red);
}

.topbar__side {
  justify-self: end;
  display: flex;
  align-items: center;
  gap: 10px;
  min-width: 0;
  color: var(--muted);
}

.topbar__queue {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  padding: 4px 9px;
  border: 1px solid var(--soft);
  border-radius: 999px;
  background: var(--paper-raised);
  color: var(--ink);
  font: inherit;
  font-size: 11.5px;
  cursor: pointer;
  white-space: nowrap;
}

.topbar__queue--active {
  border-color: var(--ink);
}

.topbar__queue--err {
  border-color: var(--red);
  color: var(--red);
}

.topbar__pill {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 3px 9px 3px 6px;
  border: 1px solid var(--soft);
  border-radius: 999px;
  background: var(--paper-raised);
  max-width: 156px;
  font: inherit;
  cursor: pointer;
  transition: border-color .2s var(--ease-out);
}

.topbar__pill:hover {
  border-color: var(--ink);
}

.topbar__dot {
  width: 7px;
  height: 7px;
  border-radius: 50%;
  background: #b0a999;
  flex: none;
}

.topbar__dot--connected {
  background: #2f7d4d;
}

.topbar__dot--connecting,
.topbar__dot--reconnecting {
  background: #d9822b;
}

.topbar__avatar {
  width: 20px;
  height: 20px;
  border-radius: 50%;
  object-fit: cover;
  flex: none;
}

.topbar__user {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  color: var(--ink);
}

.topbar__action {
  padding: 4px 8px;
  border: 1px solid transparent;
  border-radius: 6px;
  background: none;
  color: var(--ink);
  font: inherit;
  cursor: pointer;
  white-space: nowrap;
  transition: color .2s var(--ease-out), border-color .2s var(--ease-out);
}

.topbar__action:hover {
  color: var(--red);
  border-color: var(--red);
}

@media (max-width: 720px) {
  .topbar {
    grid-template-columns: auto 1fr auto;
    gap: 8px;
    padding: 0 12px;
  }

  .topbar__brand span {
    display: none;
  }

  .topbar__nav {
    gap: 2px;
    justify-self: center;
  }

  .topbar__link {
    padding: 5px 9px;
    font-size: 13px;
  }

  .topbar__pill {
    max-width: 90px;
  }
}
</style>
