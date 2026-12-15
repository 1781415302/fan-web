<script lang="ts">
import { reactive as moduleReactive } from 'vue'

// 同一番剧在途的保存请求（模块级）：写锁只在请求真正结束时解除，取消/重开表单、切换番剧、
// 详情页卸载再进入都不会解除，保证同一番剧的保存串行，后提交的修改不会被先发出的旧请求覆盖。
const savingAnimeIds = moduleReactive(new Set<number>())

type EditFields = { title: string; title_cn: string; summary: string; ep_count: number; file_path: string }
const EDIT_FIELDS = ['title', 'title_cn', 'summary', 'ep_count', 'file_path'] as const

// 保存成功的广播（模块级）：发出请求的页面实例即使已切走或卸载，同一番剧当前打开的其他编辑表单
// 也能收到本次已写入服务器的字段，合并到用户尚未修改的字段上，避免下一次保存用过期值覆盖。
const animeSavedListeners = new Set<(id: number, saved: EditFields) => void>()

// 每部番剧的保存版本（模块级）：保存成功即递增并记下已写入的字段。详情加载发起时记录版本，
// 响应回来时版本已变（加载期间有保存成功，响应可能是保存前生成的旧数据），则把期间最后一次
// 保存的字段合并到加载结果上，页面尚未加载完成时错过的保存广播也不会丢失。
const animeSaveRecords = new Map<number, { version: number; saved: EditFields }>()

function animeSaveVersion(id: number) {
  return animeSaveRecords.get(id)?.version ?? 0
}
</script>

<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, reactive, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'

import { ApiError, TOKEN_STORAGE_KEY } from '../api'
import {
  deleteAnime,
  deleteMissing,
  getAnime,
  listEpisodes,
  previewMissing,
  rebindAnime,
  scanAnime,
  updateAnime,
  type MissingPreview,
} from '../api/anime'
import { getAnimeProgress } from '../api/progress'
import { useDownload } from '../composables/useDownload'
import { useAuthStore } from '../stores/auth'
import type { Anime, Episode } from '../types/anime'
import type { AnimeProgress } from '../types/progress'

const route = useRoute()
const router = useRouter()
const authStore = useAuthStore()
const animeId = computed(() => Number(route.params.id))
const anime = ref<Anime | null>(null)
const episodes = ref<Episode[]>([])
const progressByEpisode = ref(new Map<number, AnimeProgress>())
const loading = ref(true)
const error = ref('')
const scanError = ref('')
const scanMessage = ref('')
const scanning = ref(false)
const rebinding = ref(false)
const rebindBangumiId = ref<number | ''>('')
const saving = ref(false)
// 当前路由番剧仍有保存在途：提交按钮禁用，saveEdit 拒绝再次提交。
const saveLocked = computed(() => savingAnimeIds.has(animeId.value))
const showEdit = ref(false)
const coverFailed = ref(false)
const showFullSummary = ref(false)
const downloadError = ref('')
const { downloadingId, downloadEpisode } = useDownload()
// 清理失效剧集（契约 4.1 C1）：预览只在当前番剧、当前会话且未重扫时有效；
// cleanupGeneration 递增即作废预览，迟到的预览/清理响应不再写回页面。
const missingPreview = ref<MissingPreview | null>(null)
const previewingMissing = ref(false)
const deletingMissing = ref(false)
const cleanupError = ref('')
const cleanupMessage = ref('')
let cleanupGeneration = 0
// 预览绑定发起预览时的持久化登录会话（与 api 请求拦截器同源，读 localStorage）：
// 另一标签页换号/退出只改 localStorage、不改本页 Pinia，故打开确认、发送清理、响应回写前都要复核。
let previewSessionToken: string | null = null
// 详情加载请求序号：只有最新一次 load 且其番剧 ID 仍等于当前路由时，成功/失败/finally 才回写页面，
// 防止切换番剧后旧番剧迟到的响应覆盖当前页面（随后删除/编辑/重绑会作用到路由番剧上）。
let loadSeq = 0
// 编辑表单所属的番剧 ID（openEdit 时绑定），切换番剧后不得把旧表单提交到新番剧。
let editAnimeId: number | null = null
// 路由番剧切换序号：保存/删除发起时捕获番剧 ID 与该序号，响应回来时二者都未变才算仍属于当前页面；
// 切走（含 A→B→A）后旧请求照常完成，但不得关闭新表单、刷新页面、提示错误或跳转。
let routeSeq = 0
// 编辑会话序号：打开、取消、重置编辑表单都会递增。保存只在发起时的编辑会话仍是当前会话时才关闭表单、
// 复位保存中状态；同一番剧取消后重新打开的新表单不受旧保存请求影响。
let editSession = 0
// 本编辑会话的字段基线（打开表单时的值，收到同番剧保存成功后更新为已保存的值）；
// 与基线不同的字段即用户在本会话实际修改过的字段。
let editBaseline: EditFields | null = null
// 组件已卸载（如进入同一番剧的播放页）：所有在途操作作废，不得再跳转、刷新或发起后续请求。
let unmounted = false
// ep_count 允许为 ''：v-model.number 对清空后的输入返回空字符串（并非 0），
// 提交前归一化为 0（后端 ep_count 为 int，无法绑定空字符串）。
const editForm = reactive<{
  title: string
  title_cn: string
  summary: string
  ep_count: number | ''
  file_path: string
}>({ title: '', title_cn: '', summary: '', ep_count: 0, file_path: '' })

function isLoadCurrent(seq: number, id: number) {
  return !unmounted && seq === loadSeq && id === animeId.value
}

function isOpOwned(seq: number, id: number) {
  return !unmounted && seq === routeSeq && id === animeId.value
}

function closeEdit() {
  editSession += 1
  showEdit.value = false
}

function resetEditForm() {
  editSession += 1
  showEdit.value = false
  editAnimeId = null
  editBaseline = null
  editForm.title = ''
  editForm.title_cn = ''
  editForm.summary = ''
  editForm.ep_count = 0
  editForm.file_path = ''
}

// 页面展示的番剧必须就是路由番剧，基于展示数据调用接口的操作才可执行。
function ensureDisplayedAnimeIsRoute() {
  if (anime.value && anime.value.id === animeId.value) return true
  error.value = '页面数据与当前番剧不一致，请刷新后重试'
  return false
}

async function load() {
  const seq = ++loadSeq
  const id = animeId.value
  if (!Number.isInteger(id) || id <= 0) {
    error.value = '无效的番剧 ID'
    loading.value = false
    return
  }
  loading.value = true
  error.value = ''
  scanError.value = ''
  scanMessage.value = ''
  const saveVersion = animeSaveVersion(id)
  try {
    const [loadedAnime, currentEpisodes, currentProgress] = await Promise.all([
      getAnime(id),
      listEpisodes(id),
      getAnimeProgress(id),
    ])
    if (!isLoadCurrent(seq, id)) return
    const savedMeanwhile = animeSaveVersion(id) !== saveVersion ? animeSaveRecords.get(id)?.saved : undefined
    const currentAnime = savedMeanwhile ? { ...loadedAnime, ...savedMeanwhile } : loadedAnime
    // 展示的番剧换了：旧番剧的编辑表单作废，新番剧从干净状态开始编辑。
    if (anime.value?.id !== currentAnime.id) resetEditForm()
    anime.value = currentAnime
    episodes.value = currentEpisodes
    progressByEpisode.value = new Map(currentProgress.map((progress) => [progress.episode_id, progress]))
    coverFailed.value = false
    showFullSummary.value = false
    rebindBangumiId.value = currentAnime.bangumi_id
  } catch (e: unknown) {
    if (!isLoadCurrent(seq, id)) return
    error.value = e instanceof ApiError ? e.message : '加载番剧失败'
    anime.value = null
    episodes.value = []
    progressByEpisode.value = new Map()
  } finally {
    if (isLoadCurrent(seq, id)) loading.value = false
  }
}

function openEdit() {
  if (!anime.value) return
  editSession += 1
  // 新的编辑会话复位本会话的“保存中”显示；同一番剧的在途写锁（saveLocked）不受影响。
  saving.value = false
  editAnimeId = anime.value.id
  editForm.title = anime.value.title
  editForm.title_cn = anime.value.title_cn
  editForm.summary = anime.value.summary
  editForm.ep_count = anime.value.ep_count
  editForm.file_path = anime.value.file_path
  editBaseline = {
    title: anime.value.title,
    title_cn: anime.value.title_cn,
    summary: anime.value.summary,
    ep_count: anime.value.ep_count,
    file_path: anime.value.file_path,
  }
  showEdit.value = true
}

function mergeSavedField<K extends keyof EditFields>(key: K, baseline: EditFields, saved: EditFields) {
  if (editForm[key] === baseline[key]) editForm[key] = saved[key]
}

// 同一番剧有保存成功：页面展示数据更新为已保存的值；打开中的编辑表单只覆盖用户未修改的字段，
// 用户正在输入的字段保持不变，且不自动提交。
function handleAnimeSaved(id: number, saved: EditFields) {
  if (unmounted) return
  if (anime.value && anime.value.id === id) anime.value = { ...anime.value, ...saved }
  if (!showEdit.value || editAnimeId !== id || !editBaseline) return
  const baseline = editBaseline
  for (const key of EDIT_FIELDS) mergeSavedField(key, baseline, saved)
  editBaseline = { ...saved }
}
animeSavedListeners.add(handleAnimeSaved)

async function saveEdit() {
  if (!ensureDisplayedAnimeIsRoute()) return
  if (editAnimeId !== animeId.value) {
    error.value = '编辑表单不属于当前番剧，请重新打开编辑'
    showEdit.value = false
    return
  }
  const id = animeId.value
  // 同一番剧上一次保存尚未结束：不再发出第二个写请求。
  if (savingAnimeIds.has(id)) return
  const seq = routeSeq
  const session = editSession
  savingAnimeIds.add(id)
  saving.value = true
  error.value = ''
  // ep_count 允许为 '' 或小数输入，提交前统一归一化为非负整数（后端字段为 int）。
  const epCount = Math.max(0, Math.floor(Number(editForm.ep_count) || 0))
  const payload: EditFields = {
    title: editForm.title,
    title_cn: editForm.title_cn,
    summary: editForm.summary,
    ep_count: epCount,
    file_path: editForm.file_path,
  }
  try {
    await updateAnime(id, payload)
    animeSaveRecords.set(id, { version: animeSaveVersion(id) + 1, saved: payload })
    for (const listener of animeSavedListeners) listener(id, payload)
    if (!isOpOwned(seq, id)) return
    if (session === editSession) {
      showEdit.value = false
      await load()
    } else if (!showEdit.value) {
      // 表单已取消且未重新打开：仍刷新页面数据；已重新打开新表单则不关闭、不刷新（刷新会隐藏表单）。
      await load()
    }
  } catch (e: unknown) {
    if (!isOpOwned(seq, id)) return
    // 与成功分支同样校验编辑会话：已重新打开新表单时，旧会话的失败不提示到新会话上。
    if (session !== editSession && showEdit.value) return
    error.value = e instanceof ApiError ? e.message : '保存失败'
  } finally {
    savingAnimeIds.delete(id)
    if (isOpOwned(seq, id) && session === editSession) saving.value = false
  }
}

async function handleScan() {
  if (!ensureDisplayedAnimeIsRoute()) return
  // 重扫会改变剧集快照，旧预览作废，须重新预览。
  invalidateMissingPreview()
  const id = animeId.value
  scanning.value = true
  scanError.value = ''
  scanMessage.value = ''
  try {
    const result = await scanAnime(id)
    // 扫描期间已切到别的番剧或页面已卸载：旧番剧的剧集不得写回，也不再刷新进度。
    if (unmounted || id !== animeId.value) return
    episodes.value = result.episodes
    await refreshProgress()
    if (id !== animeId.value) return
    scanMessage.value = `扫描完成，共识别 ${result.scanned} 集`
  } catch (e: unknown) {
    if (id !== animeId.value) return
    scanError.value = e instanceof ApiError ? e.message : '扫描失败'
  } finally {
    scanning.value = false
  }
}

async function handleRebind() {
  if (!ensureDisplayedAnimeIsRoute()) return
  const id = animeId.value
  const bangumiId = rebindBangumiId.value === '' ? 0 : Number(rebindBangumiId.value)
  if (!Number.isInteger(bangumiId) || bangumiId <= 0) {
    error.value = 'bangumi_id 必须大于 0'
    return
  }
  rebinding.value = true
  error.value = ''
  scanMessage.value = ''
  try {
    const updated = await rebindAnime(id, bangumiId)
    // 重绑期间已切到别的番剧：旧番剧的结果不得覆盖当前页面。
    if (id !== animeId.value || updated.id !== id) return
    anime.value = updated
    coverFailed.value = false
    rebindBangumiId.value = updated.bangumi_id
    scanMessage.value = '重绑成功'
  } catch (e: unknown) {
    if (id !== animeId.value) return
    error.value = e instanceof ApiError ? e.message : '重绑失败'
  } finally {
    rebinding.value = false
  }
}

async function handleDelete() {
  if (!ensureDisplayedAnimeIsRoute()) return
  if (!window.confirm('确定删除这部番剧吗？关联的集数也会一并删除。')) return
  const id = animeId.value
  const seq = routeSeq
  try {
    await deleteAnime(id)
    if (!isOpOwned(seq, id)) return
    await router.replace({ name: 'anime-list' })
  } catch (e: unknown) {
    if (!isOpOwned(seq, id)) return
    error.value = e instanceof ApiError ? e.message : '删除失败'
  }
}

function currentSessionToken() {
  return window.localStorage.getItem(TOKEN_STORAGE_KEY)
}

function isPreviewSessionCurrent(token: string | null) {
  return currentSessionToken() === token
}

// 会话已不是预览时的会话：立即作废旧预览并要求重新预览。
function dropPreviewForSessionChange() {
  invalidateMissingPreview()
  cleanupError.value = '登录会话已变化，请重新预览'
}

// 另一标签页修改了登录 token（含 clear() 时 key 为 null）：与预览绑定的会话不同即作废。
function handleStorage(event: StorageEvent) {
  if (event.key !== null && event.key !== TOKEN_STORAGE_KEY) return
  if (!missingPreview.value && !previewingMissing.value && !deletingMissing.value) return
  if (!isPreviewSessionCurrent(previewSessionToken)) dropPreviewForSessionChange()
}

function invalidateMissingPreview() {
  cleanupGeneration += 1
  missingPreview.value = null
  previewingMissing.value = false
  deletingMissing.value = false
  cleanupError.value = ''
  cleanupMessage.value = ''
}

async function handlePreviewMissing() {
  if (previewingMissing.value || deletingMissing.value) return
  if (!ensureDisplayedAnimeIsRoute()) return
  invalidateMissingPreview()
  const generation = cleanupGeneration
  const id = animeId.value
  const sessionToken = currentSessionToken()
  previewSessionToken = sessionToken
  previewingMissing.value = true
  try {
    // 显式传入本页记录的会话 token（为 null 时也原样传入，不让 API 默认参数再读一次存储）。
    const preview = await previewMissing(id, sessionToken)
    if (generation !== cleanupGeneration) return
    if (!isPreviewSessionCurrent(sessionToken)) return dropPreviewForSessionChange()
    missingPreview.value = preview
  } catch (e: unknown) {
    if (generation !== cleanupGeneration) return
    if (!isPreviewSessionCurrent(sessionToken)) return dropPreviewForSessionChange()
    cleanupError.value = e instanceof ApiError ? e.message : '预览失效剧集失败'
  } finally {
    if (generation === cleanupGeneration) previewingMissing.value = false
  }
}

async function handleDeleteMissing() {
  const preview = missingPreview.value
  if (!preview || preview.items.length === 0 || deletingMissing.value || previewingMissing.value) return
  const sessionToken = previewSessionToken
  if (!isPreviewSessionCurrent(sessionToken)) return dropPreviewForSessionChange()
  if (
    !window.confirm(
      `确定清理这 ${preview.items.length} 集失效剧集吗？只删除数据库中的剧集记录、观看进度和待同步队列，磁盘文件不受影响。`,
    )
  ) {
    return
  }
  // 确认框打开期间会话可能已在别的标签页变化：紧邻发送再复核一次。
  if (!isPreviewSessionCurrent(sessionToken)) return dropPreviewForSessionChange()
  const generation = cleanupGeneration
  const id = animeId.value
  deletingMissing.value = true
  cleanupError.value = ''
  cleanupMessage.value = ''
  try {
    // 携带预览快照与预览中的全部剧集 ID，由服务端复核后整批删除。
    // 显式传入发送前刚复核过的预览会话 token，不再由 API 默认参数重复读取存储。
    const result = await deleteMissing(
      id,
      preview.revision,
      preview.items.map((item) => item.episode_id),
      sessionToken,
    )
    if (generation !== cleanupGeneration) return
    if (!isPreviewSessionCurrent(sessionToken)) return dropPreviewForSessionChange()
    missingPreview.value = null
    await load()
    if (generation !== cleanupGeneration) return
    if (!isPreviewSessionCurrent(sessionToken)) return dropPreviewForSessionChange()
    cleanupMessage.value = `已清理 ${result.deleted} 集失效剧集`
  } catch (e: unknown) {
    if (generation !== cleanupGeneration) return
    if (!isPreviewSessionCurrent(sessionToken)) return dropPreviewForSessionChange()
    // 失败（含快照冲突）后旧预览作废，必须重新预览。
    missingPreview.value = null
    cleanupError.value = `${e instanceof ApiError ? e.message : '清理失效剧集失败'}，请重新预览`
  } finally {
    if (generation === cleanupGeneration) deletingMissing.value = false
  }
}

function displayTitle() {
  return anime.value?.title_cn || anime.value?.title || ''
}

const watchedCount = computed(() => {
  let count = 0
  for (const progress of progressByEpisode.value.values()) {
    if (progress.watched) count += 1
  }
  return count
})

const progressTotal = computed(() => {
  if (anime.value?.ep_count && anime.value.ep_count > 0) return anime.value.ep_count
  return episodes.value.length
})

const progressPercent = computed(() => {
  if (progressTotal.value <= 0) return 0
  return Math.min(100, Math.max(0, Math.round((watchedCount.value / progressTotal.value) * 100)))
})

function episodeStatus(episode: Episode) {
  const progress = progressByEpisode.value.get(episode.id)
  if (progress?.watched) return '已看'
  if ((progress?.position || 0) > 0) return '进行中'
  return '未看'
}

const continueEpisode = computed(() => {
  const inProgress = episodes.value.find((episode) => {
    const progress = progressByEpisode.value.get(episode.id)
    return !progress?.watched && (progress?.position || 0) > 0
  })
  return inProgress || episodes.value.find((episode) => !progressByEpisode.value.get(episode.id)?.watched) || null
})

const summaryExpandable = computed(() => {
  const summary = anime.value?.summary || ''
  return summary.split(/\r?\n/).length > 6 || summary.length > 260
})

function openEpisode(episodeID: number) {
  void router.push({ name: 'watch', params: { id: animeId.value, epId: episodeID } })
}

async function handleDownload(episode: Episode) {
  downloadError.value = ''
  try {
    await downloadEpisode(episode)
  } catch (e: unknown) {
    downloadError.value = e instanceof ApiError ? e.message : '下载失败'
  }
}

async function refreshProgress() {
  const id = animeId.value
  try {
    const currentProgress = await getAnimeProgress(id)
    if (id !== animeId.value) return
    progressByEpisode.value = new Map(currentProgress.map((progress) => [progress.episode_id, progress]))
  } catch (e: unknown) {
    if (id !== animeId.value) return
    if (!scanError.value) scanError.value = e instanceof ApiError ? e.message : '刷新观看进度失败'
  }
}

watch(
  animeId,
  () => {
    routeSeq += 1
    // 旧番剧的保存仍在途时其 finally 不再复位 saving，切换时直接复位，新页面的保存按钮可用。
    saving.value = false
    invalidateMissingPreview()
    void load()
  },
  { immediate: true },
)
// 会话变更（换号、退出）后清理预览作废。
watch([() => authStore.token, () => authStore.user?.id], () => invalidateMissingPreview())
// 跨标签页会话变化只体现在 localStorage，经 storage 事件感知。
onMounted(() => window.addEventListener('storage', handleStorage))
onBeforeUnmount(() => {
  animeSavedListeners.delete(handleAnimeSaved)
  window.removeEventListener('storage', handleStorage)
  // 卸载时统一作废在途的加载、保存、删除与清理操作（含同一番剧 ID 下离开详情页的情况）。
  unmounted = true
  routeSeq += 1
  loadSeq += 1
  editSession += 1
  invalidateMissingPreview()
})
</script>

<template>
  <section class="detail-page" aria-labelledby="detail-title">
    <p v-if="error" class="error-msg" role="alert">{{ error }}</p>
    <div v-if="loading" class="empty-state" aria-live="polite">加载中...</div>
    <div v-else-if="!anime" class="empty-state">番剧不存在</div>
    <template v-else>
      <header class="detail-hero">
        <div class="detail-cover-wrap">
          <img
            v-if="anime.cover && !coverFailed"
            :src="anime.cover"
            :alt="`${displayTitle()}封面`"
            class="detail-cover"
            @error="coverFailed = true"
          />
          <div v-else class="detail-cover placeholder-cover">无封面</div>
        </div>
        <div class="detail-info">
          <div class="detail-kicker-row">
            <p class="eyebrow">番剧详情</p>
            <span class="detail-state">本地收藏</span>
          </div>
          <h1 id="detail-title">{{ displayTitle() }}</h1>
          <p v-if="anime.title_cn && anime.title" class="sub-title">{{ anime.title }}</p>
          <p class="meta">{{ anime.ep_count > 0 ? `全${anime.ep_count}话` : '集数未知' }}<span v-if="anime.file_path"> · {{ anime.file_path }}</span></p>
          <div class="detail-stats" aria-label="番剧统计">
            <div class="detail-stat">
              <span>观看进度</span>
              <strong>{{ watchedCount }} / {{ progressTotal }}</strong>
            </div>
            <div class="detail-stat">
              <span>当前状态</span>
              <strong>{{ continueEpisode ? `第 ${continueEpisode.ep_number} 话` : '已看完' }}</strong>
            </div>
            <div class="detail-stat">
              <span>已入库集数</span>
              <strong>{{ episodes.length }} 集</strong>
            </div>
          </div>
          <div class="detail-progress">
            <div class="progress-meta">
              <span>观看完成度</span>
              <strong>{{ progressPercent }}%</strong>
            </div>
            <div
              class="progress-track"
              role="progressbar"
              aria-label="观看完成度"
              aria-valuemin="0"
              aria-valuemax="100"
              :aria-valuenow="progressPercent"
            >
              <span class="progress-fill" :style="{ width: `${progressPercent}%` }"></span>
            </div>
          </div>
          <div class="actions">
            <button v-if="continueEpisode" type="button" class="primary-btn" @click="openEpisode(continueEpisode.id)">
              继续播放
            </button>
            <template v-if="authStore.isAdmin">
              <button type="button" class="action-btn" @click="openEdit">编辑信息</button>
              <button type="button" class="action-btn" :disabled="scanning || deletingMissing" @click="handleScan">
                {{ scanning ? '扫描中...' : '扫描文件' }}
              </button>
              <button
                type="button"
                class="action-btn"
                :disabled="scanning || previewingMissing || deletingMissing"
                @click="handlePreviewMissing"
              >
                {{ previewingMissing ? '检查中...' : '清理失效剧集' }}
              </button>
              <button type="button" class="action-btn danger" @click="handleDelete">删除番剧</button>
            </template>
          </div>
          <form v-if="authStore.isAdmin" class="rebind-form" @submit.prevent="handleRebind">
            <div class="form-field">
              <label for="rebind-bangumi-id">重绑 Bangumi ID</label>
              <input
                id="rebind-bangumi-id"
                v-model.number="rebindBangumiId"
                type="number"
                min="1"
                required
              />
            </div>
            <button type="submit" class="action-btn" :disabled="rebinding">
              {{ rebinding ? '重绑中...' : '重绑' }}
            </button>
          </form>
          <p v-if="scanMessage" class="scan-msg" role="status">{{ scanMessage }}</p>
          <p v-if="scanError" class="error-msg" role="alert">{{ scanError }}</p>
          <p v-if="authStore.isAdmin && cleanupMessage" class="scan-msg" role="status">{{ cleanupMessage }}</p>
          <p v-if="authStore.isAdmin && cleanupError" class="error-msg" role="alert">{{ cleanupError }}</p>
          <section
            v-if="authStore.isAdmin && missingPreview"
            class="cleanup-panel"
            aria-labelledby="cleanup-title"
          >
            <h2 id="cleanup-title">清理失效剧集</h2>
            <p class="cleanup-note">
              只删除数据库中的剧集记录、全部用户的观看进度和待同步队列，磁盘文件不受影响。
            </p>
            <p v-if="missingPreview.items.length === 0" class="cleanup-empty">没有失效剧集，所有剧集文件均在磁盘上</p>
            <template v-else>
              <table class="cleanup-table" aria-label="失效剧集列表">
                <thead>
                  <tr><th scope="col">集号</th><th scope="col">文件</th><th scope="col">观看进度</th><th scope="col">待同步</th></tr>
                </thead>
                <tbody>
                  <tr v-for="item in missingPreview.items" :key="item.episode_id">
                    <td>第 {{ item.ep_number }} 话</td>
                    <td class="cleanup-file">{{ item.file_name }}</td>
                    <td>{{ item.progress_count }} 条</td>
                    <td>{{ item.pending_count }} 条</td>
                  </tr>
                </tbody>
              </table>
            </template>
            <div class="form-actions">
              <button
                v-if="missingPreview.items.length > 0"
                type="button"
                class="action-btn danger"
                :disabled="deletingMissing"
                @click="handleDeleteMissing"
              >
                {{ deletingMissing ? '清理中...' : `确认清理 ${missingPreview.items.length} 集` }}
              </button>
              <button type="button" class="action-btn" :disabled="deletingMissing" @click="invalidateMissingPreview">
                关闭
              </button>
            </div>
          </section>
        </div>
      </header>

      <section class="detail-summary" aria-labelledby="summary-title">
        <div class="section-heading">
          <div>
            <p class="section-kicker">Synopsis</p>
            <h2 id="summary-title">简介</h2>
          </div>
          <button v-if="summaryExpandable" type="button" class="summary-toggle" @click="showFullSummary = !showFullSummary">
            {{ showFullSummary ? '收起简介' : '展开简介' }}
          </button>
        </div>
        <p class="summary" :class="{ 'summary-collapsed': summaryExpandable && !showFullSummary }">
          {{ anime.summary || '暂无简介' }}
        </p>
      </section>

      <form v-if="showEdit && authStore.isAdmin" class="edit-form" @submit.prevent="saveEdit">
        <div class="edit-heading">
          <div>
            <p class="section-kicker">Metadata</p>
            <h2 id="edit-form-title">编辑番剧</h2>
          </div>
          <button type="button" class="edit-dismiss" @click="closeEdit">取消编辑</button>
        </div>
        <div class="edit-grid">
          <div class="form-field"><label for="edit-title">原名</label><input id="edit-title" v-model="editForm.title" type="text" required /></div>
          <div class="form-field"><label for="edit-title-cn">中文标题</label><input id="edit-title-cn" v-model="editForm.title_cn" type="text" /></div>
          <div class="form-field edit-field-wide"><label for="edit-summary">简介</label><textarea id="edit-summary" v-model="editForm.summary" rows="5"></textarea></div>
          <div class="form-field"><label for="edit-ep-count">总集数</label><input id="edit-ep-count" v-model.number="editForm.ep_count" type="number" min="0" /></div>
          <div class="form-field"><label for="edit-file-path">文件目录</label><input id="edit-file-path" v-model="editForm.file_path" type="text" placeholder="留空则扫描根目录" /></div>
        </div>
        <div class="form-actions">
          <button type="submit" class="primary-btn" :disabled="saving || saveLocked">{{ saving ? '保存中...' : '保存修改' }}</button>
          <p v-if="saveLocked && !saving" class="meta" role="status">上一次保存尚未完成，完成后可再次提交</p>
          <button type="button" class="action-btn" @click="closeEdit">取消</button>
        </div>
      </form>

      <section class="episode-section" aria-labelledby="episodes-title">
        <div class="episode-heading">
          <div>
            <p class="section-kicker">Episodes</p>
            <h2 id="episodes-title">集数列表</h2>
          </div>
          <span class="episode-count">{{ episodes.length }} 集已入库</span>
          <button v-if="continueEpisode" type="button" class="primary-btn" @click="openEpisode(continueEpisode.id)">
            从第 {{ continueEpisode.ep_number }} 话继续
          </button>
        </div>
        <div v-if="episodes.length === 0" class="empty-state">暂无集数，请扫描文件</div>
        <div v-else class="episode-grid">
          <div v-for="episode in episodes" :key="episode.id" class="episode-cell">
            <button
              type="button"
              class="episode-tile"
              :class="`tile-${episodeStatus(episode)}`"
              :aria-label="`第 ${episode.ep_number} 话，${episodeStatus(episode)}`"
              @click="openEpisode(episode.id)"
            >
              <span class="episode-number">第 {{ episode.ep_number }} 话</span>
              <span class="episode-status" :class="`status-${episodeStatus(episode)}`">{{ episodeStatus(episode) }}</span>
            </button>
            <button
              type="button"
              class="episode-download"
              :disabled="downloadingId === episode.id"
              :aria-label="'下载第 ' + episode.ep_number + ' 话'"
              @click="handleDownload(episode)"
            >
              <svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" focusable="false"><path d="M8 2v8m0 0L4.8 6.8M8 10l3.2-3.2M2.8 13.2h10.4" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/></svg>
            </button>
          </div>
        </div>
        <p v-if="downloadError" class="error-msg" role="alert">{{ downloadError }}</p>
      </section>
    </template>
  </section>
</template>

<style scoped>
.detail-page { max-width: 1180px; margin: 0 auto; padding-bottom: 32px; }
.detail-hero { display: grid; grid-template-columns: 220px minmax(0, 1fr); gap: 34px; padding: 12px 0 40px; border-bottom: 1px solid var(--border-color); }
.detail-cover-wrap { width: 220px; aspect-ratio: 2 / 3; overflow: hidden; border: 1px solid var(--border-color); border-radius: var(--radius-lg); background: var(--surface-color); box-shadow: var(--shadow-lg); }
.detail-cover { display: flex; width: 100%; height: 100%; align-items: center; justify-content: center; object-fit: cover; color: var(--text-muted-color); font-size: 13px; }
.detail-info { min-width: 0; align-self: center; }
.detail-kicker-row { display: flex; align-items: center; gap: 10px; }
.detail-kicker-row .eyebrow { margin-bottom: 0; }
.detail-state { padding: 5px 9px; border: 1px solid var(--primary-soft-border); border-radius: 999px; background: var(--primary-soft-bg); color: var(--primary-hover-color); font-size: 12px; }
h1 { max-width: 780px; margin: 14px 0 8px; color: var(--text-color); font-size: 40px; font-weight: 700; line-height: 1.15; overflow-wrap: anywhere; }
.sub-title { margin-bottom: 10px; color: var(--text-secondary); font-size: 15px; }
.meta { max-width: 800px; margin-bottom: 24px; overflow-wrap: anywhere; color: var(--text-secondary); font-size: 14px; }
.detail-stats { display: grid; max-width: 680px; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 14px; margin-bottom: 22px; }
.detail-stat { min-width: 0; padding-left: 14px; border-left: 1px solid var(--border-color); }
.detail-stat:first-child { padding-left: 0; border-left: 0; }
.detail-stat span { display: block; color: var(--text-muted-color); font-size: 12px; }
.detail-stat strong { display: block; margin-top: 6px; overflow: hidden; color: var(--text-color); font-size: 15px; text-overflow: ellipsis; white-space: nowrap; }
.detail-progress { max-width: 680px; margin-bottom: 24px; }
.progress-meta { display: flex; justify-content: space-between; gap: 12px; margin-bottom: 8px; color: var(--text-secondary); font-size: 12px; }
.progress-meta strong { color: var(--accent-color); }
.progress-track { height: 6px; overflow: hidden; border-radius: 999px; background: var(--border-color); }
.progress-fill { display: block; height: 100%; border-radius: inherit; background: var(--accent-color); transition: width 240ms ease-out; }
.actions, .form-actions { display: flex; flex-wrap: wrap; gap: 10px; }
.rebind-form { display: flex; flex-wrap: wrap; align-items: end; gap: 10px; margin-top: 14px; max-width: 420px; }
.rebind-form .form-field { flex: 1 1 180px; }
.cleanup-panel { max-width: 680px; margin-top: 16px; padding: 16px; border: 1px solid var(--border-color); border-radius: var(--radius-md); background: var(--surface-color); }
.cleanup-panel h2 { margin-bottom: 8px; color: var(--text-color); font-size: 16px; font-weight: 700; }
.cleanup-note, .cleanup-empty { margin-bottom: 12px; color: var(--text-secondary); font-size: 13px; }
.cleanup-table { width: 100%; border-collapse: collapse; font-size: 13px; }
.cleanup-table th, .cleanup-table td { padding: 6px 8px; border-bottom: 1px solid var(--border-color); text-align: left; }
.cleanup-table th { color: var(--text-muted-color); font-weight: 600; }
.cleanup-file { overflow-wrap: anywhere; }
.cleanup-panel .form-actions { margin-top: 12px; }
.scan-msg { margin-top: 12px; color: var(--success-color); font-size: 13px; }
.detail-summary { padding: 32px 0; border-bottom: 1px solid var(--border-color); }
.section-heading { display: flex; align-items: end; justify-content: space-between; gap: 18px; margin-bottom: 14px; }
.section-kicker { margin-bottom: 5px; color: var(--text-muted-color); font-size: 11px; font-weight: 700; text-transform: uppercase; }
.section-heading h2, .edit-heading h2, .episode-heading h2 { color: var(--text-color); font-size: 21px; font-weight: 700; }
.summary { max-width: 820px; color: var(--text-secondary); font-size: 15px; line-height: 1.85; white-space: pre-wrap; }
.summary-collapsed { display: -webkit-box; overflow: hidden; -webkit-box-orient: vertical; -webkit-line-clamp: 6; }
.summary-toggle, .edit-dismiss { min-height: 40px; padding: 0 10px; border: 0; border-radius: var(--radius-sm); background: transparent; color: var(--accent-color); font-size: 13px; cursor: pointer; }
.summary-toggle:hover, .edit-dismiss:hover { background: var(--surface-hover); color: var(--accent-hover-text); }
.edit-form { margin: 32px 0; padding: 22px; border: 1px solid var(--border-color); border-radius: var(--radius-md); background: var(--surface-color); box-shadow: var(--shadow-sm); }
.edit-heading { display: flex; align-items: start; justify-content: space-between; gap: 16px; margin-bottom: 20px; }
.edit-grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 16px; }
.edit-field-wide { grid-column: 1 / -1; }
.form-field label { display: block; margin-bottom: 7px; color: var(--text-secondary); font-size: 13px; font-weight: 600; }
.form-field input, .form-field textarea { width: 100%; min-height: 46px; padding: 10px 12px; border: 1px solid var(--border-strong-color); border-radius: var(--radius-sm); background: var(--surface-muted-color); color: var(--text-color); outline: none; font: inherit; resize: vertical; transition: border-color 180ms ease-out, box-shadow 180ms ease-out; }
.form-field textarea { min-height: 124px; }
.form-field input:focus, .form-field textarea:focus { border-color: var(--accent-color); box-shadow: 0 0 0 4px var(--accent-glow); }
.form-actions { margin-top: 20px; }
.episode-section { padding-top: 32px; }
.episode-heading { display: flex; align-items: end; gap: 18px; margin-bottom: 18px; }
.episode-count { margin-right: auto; color: var(--text-muted-color); font-size: 13px; }
.episode-cell { position: relative; }
.episode-cell .episode-tile { width: 100%; }
.episode-download { position: absolute; top: 6px; right: 6px; display: inline-flex; width: 30px; height: 30px; align-items: center; justify-content: center; padding: 0; border: 1px solid var(--border-color); border-radius: 999px; background: var(--surface-color); color: var(--text-secondary); cursor: pointer; transition: border-color 180ms ease-out, color 180ms ease-out, box-shadow 180ms ease-out; }
.episode-download:hover, .episode-download:focus-visible { border-color: var(--accent-color); color: var(--accent-color); box-shadow: var(--shadow-sm); outline: none; }
.episode-download:disabled { opacity: 0.55; cursor: default; }
.episode-download svg { width: 14px; height: 14px; }
.episode-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(116px, 1fr)); gap: 10px; }
.episode-tile { display: flex; min-height: 72px; flex-direction: column; align-items: flex-start; justify-content: space-between; gap: 8px; padding: 12px; border: 1px solid var(--border-color); border-radius: var(--radius-md); background: var(--surface-color); color: var(--text-color); text-align: left; cursor: pointer; transition: background-color 180ms ease-out, border-color 180ms ease-out, box-shadow 180ms ease-out; }
.episode-tile:hover, .episode-tile:focus-visible { border-color: var(--accent-color); background: var(--surface-raised-color); box-shadow: var(--shadow-sm); outline: none; }
.episode-tile.tile-已看 { border-color: var(--success-border); }
.episode-tile.tile-进行中 { border-color: var(--warning-border); }
.episode-number { font-size: 14px; font-weight: 600; }
.episode-status { font-size: 12px; }
.status-已看 { color: var(--success-color); }
.status-进行中 { color: var(--warning-color); }
.status-未看 { color: var(--text-muted-color); }
@media (max-width: 760px) { .detail-hero { grid-template-columns: 160px minmax(0, 1fr); gap: 24px; } .detail-cover-wrap { width: 160px; } h1 { font-size: 32px; } .episode-heading { align-items: flex-start; flex-wrap: wrap; } .episode-heading .episode-count { margin-right: 0; } }
@media (max-width: 560px) { .detail-hero { display: block; } .detail-cover-wrap { width: 148px; margin-bottom: 24px; } h1 { font-size: 30px; } .detail-stats { gap: 8px; } .detail-stat { padding-left: 8px; } .detail-stat strong { font-size: 13px; } .edit-grid { grid-template-columns: 1fr; } .edit-field-wide { grid-column: auto; } .section-heading { align-items: flex-start; flex-direction: column; gap: 8px; } .episode-heading .primary-btn { width: 100%; } }
</style>
