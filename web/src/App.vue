<script setup>
import TopBar from './components/TopBar.vue'
import Toasts from './components/Toasts.vue'
import UploadQueueDrawer from './components/UploadQueueDrawer.vue'
import AccountModal from './components/AccountModal.vue'
</script>

<template>
  <TopBar />
  <router-view v-slot="{ Component }">
    <transition name="fade" mode="out-in">
      <component :is="Component" />
    </transition>
  </router-view>
  <UploadQueueDrawer />
  <AccountModal />
  <Toasts />
</template>
