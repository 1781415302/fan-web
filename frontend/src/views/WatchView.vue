<script setup lang="ts">
import Artplayer from 'artplayer'
import { computed, nextTick, onBeforeUnmount, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'

import { ApiError, TOKEN_STORAGE_KEY } from '../api'
import {
  getStreamUrl,
  getSubtitleTracks,
  getSubtitleUrl,
  requestMediaToken,
  type SubtitleTrack,
} from '../api/episode'
import { getAnime, listEpisodes } from '../api/anime'
import { getAnimeProgress, reportProgress } from '../api/progress'
import { PlaybackLedger } from '../composables/playbackLedger'
import { useDownload } from '../composables/useDownload'
import { useThemeStore } from '../stores/theme'
import type { Anime, Episode } from '../types/anime'
import type { AnimeProgress } from '../types/progress'

const themeStore = useThemeStore()

const route = useRoute()
const router = useRouter()

const animeId = computed(() => Number(route.params.id))
const episodeId = computed(() => Number(route.params.epId))
const anime = ref<Anime | null>(null)
const episodes = ref<Episode[]>([])
const progressByEpisode = ref(new Map<number, AnimeProgress>())
const loading = ref(true)
const error = ref('')
const playerError = ref('')
const progressError = ref('')
// 手动「标为已看完」：在途 episode ID 需要驱动按钮文案，故用整体替换的响应式 Map；
// 值是该次登记独有的标识，请求结束时只能释放自己登记的条目（会话切换后旧请求不得放开新请求的在途状态）。
// 已确认 ID 仅用于与加载结果、自动上报响应取 watched 并集，随组件卸载清空。
const markingEpisodeIds = ref(new Map<number, symbol>())
const manualWatchedError = ref('')
const downloadError = ref('')
const { downloadingId, downloadEpisode } = useDownload()
const statusMessage = ref('')
const currentPosition = ref(0)
const currentDuration = ref(0)
type PlaybackRateOption = 0.5 | 1 | 1.25 | 1.5 | 2
type SubtitleFontSizeOption = 20 | 24 | 28
const subtitleFontSizeOptions: ReadonlyArray<{ value: SubtitleFontSizeOption; label: string }> = [
  { value: 20, label: '小' },
  { value: 24, label: '中' },
  { value: 28, label: '大' },
]
const subtitleFontSizeStorageKey = 'fan_web_subtitle_font_size'
const subtitleFullscreenReferenceHeight = 540
const subtitleFullscreenMaxScale = 2
const playbackRate = ref<PlaybackRateOption>(1)
const subtitleTracks = ref<SubtitleTrack[]>([])
const subtitleFontSize = ref<SubtitleFontSizeOption>(readSubtitleFontSize())
const mediaToken = ref('')
const playerContainer = ref<HTMLDivElement | null>(null)

let player: Artplayer | null = null
let activeEpisode: Episode | null = null
let progressTimer: ReturnType<typeof setInterval> | undefined
let loadSerial = 0
let playerSerial = 0
let unmounted = false
const confirmedWatchedIds = new Set<number>()
let reportChain: Promise<void> = Promise.resolve()
// 本页登录会话的断点账本：自动/暂停/结束/销毁保存入队前记入，GET 前取读取栅栏，
// 用于在服务端尚未确认最新断点时恢复到本地最新正位置。换号（load 发现会话变化）时整体替换。
let playbackLedger = new PlaybackLedger()

// 媒体票据有效期 12h（backend mediaTokenTTL），过期后 stream/subtitle 会返回
// 200+JSON 错误体导致播放中断。以下状态用于在过期前预取新票据并重载播放器。
const mediaTokenRefreshMarginMs = 5 * 60_000
let mediaTokenExpiresAt = 0
let mediaTokenRefreshTimer: ReturnType<typeof setTimeout> | undefined
let mediaTokenRefreshInFlight = false
let pendingResumeAfterReload = -1
let pendingResumeShouldPlay = false
let activeSubtitleTrack: number | null = null

const displayTitle = computed(() => anime.value?.title_cn || anime.value?.title || '')
const currentEpisode = computed(() => episodes.value.find((episode) => episode.id === episodeId.value) || null)
const currentIndex = computed(() => episodes.value.findIndex((episode) => episode.id === episodeId.value))
const watchedCount = computed(() => {
  let count = 0
  for (const progress of progressByEpisode.value.values()) {
    if (progress.watched) count += 1
  }
  return count
})
const totalEpisodeCount = computed(() => {
  if (anime.value?.ep_count && anime.value.ep_count > 0) return anime.value.ep_count
  return episodes.value.length
})
const currentProgress = computed(() => progressByEpisode.value.get(episodeId.value))
const currentStatus = computed(() => {
  if (currentProgress.value?.watched) return '已看'
  if ((currentProgress.value?.position || 0) > 0) return '进行中'
  return '未看'
})
const isCurrentMarking = computed(() => markingEpisodeIds.value.has(episodeId.value))
const markWatchedLabel = computed(() => {
  if (currentProgress.value?.watched) return '已看完'
  if (isCurrentMarking.value) return '标记中…'
  return '标为已看完'
})

function formatTime(value: number) {
  if (!Number.isFinite(value) || value < 0) return '00:00'
  const seconds = Math.floor(value)
  const hours = Math.floor(seconds / 3600)
  const minutes = Math.floor((seconds % 3600) / 60)
  const remainder = seconds % 60
  if (hours > 0) {
    return `${String(hours).padStart(2, '0')}:${String(minutes).padStart(2, '0')}:${String(remainder).padStart(2, '0')}`
  }
  return `${String(minutes).padStart(2, '0')}:${String(remainder).padStart(2, '0')}`
}

function episodeStatus(episode: Episode) {
  const progress = progressByEpisode.value.get(episode.id)
  if (progress?.watched) return '已看'
  if ((progress?.position || 0) > 0) return '进行中'
  return '未看'
}

function stopProgressTimer() {
  if (progressTimer) {
    clearInterval(progressTimer)
    progressTimer = undefined
  }
}

function startProgressTimer() {
  stopProgressTimer()
  progressTimer = setInterval(() => {
    if (player?.playing && activeEpisode) {
      void queueProgressReport(player, activeEpisode)
    }
  }, 10_000)
}

function currentSessionToken() {
  return window.localStorage.getItem(TOKEN_STORAGE_KEY)
}

// 本页加载时（load()）的登录会话。所有进度写操作（自动保存、退出最终保存、手动标记）都绑定它：
// 另一标签页换了账号后，旧页不得再用新账号的凭据发请求，响应也不得再写 UI。
let loadedSessionToken: string | null = currentSessionToken()
function isLoadedSessionCurrent(token: string | null) {
  return currentSessionToken() === token
}

// 显式携带绑定会话的 token 发送进度（无 token 的会话沿用默认行为），请求不会再被换成新账号的凭据。
function sendProgress(episodeId: number, position: number, watched: boolean, sessionToken: string | null) {
  return sessionToken
    ? reportProgress(episodeId, position, watched, sessionToken)
    : reportProgress(episodeId, position, watched)
}

function updateProgressState(id: number, position: number, watched: boolean) {
  const next = new Map(progressByEpisode.value)
  next.set(id, {
    episode_id: id,
    position,
    watched,
    updated_at: new Date().toISOString(),
  })
  progressByEpisode.value = next
}

function queueProgressReport(instance: Artplayer, episode: Episode, forceWatched = false, onSaved?: () => void) {
  const position = Math.max(0, Math.floor(Number.isFinite(instance.currentTime) ? instance.currentTime : 0))
  const duration = Number.isFinite(instance.duration) ? instance.duration : 0
  const watched = forceWatched || (duration > 0 && position / duration >= 0.9)
  return enqueueProgressReport(episode, position, watched, loadSerial, onSaved)
}

// 所有进度保存（含销毁时的最终保存）都经同一串行队列，保证同一集不会乱序覆盖。
// serial 为发起保存时所属的加载序号：切集/卸载后到达的旧响应不得再写当前页面的 UI 状态。
// onSaved 只在本次保存成功且仍属当前加载时调用（用于「已保存」类提示，等待期间不提前显示）。
function enqueueProgressReport(
  episode: Episode,
  position: number,
  watched: boolean,
  serial: number,
  onSaved?: () => void,
) {
  // 绑定本页加载时的登录会话（与 api 请求拦截器同源）：入队时、发送前都要求当前会话仍是它，
  // 否则丢弃这次保存，不发请求也不写 UI；响应返回后会话已变同样不写 UI（成功/失败一样）。
  const sessionToken = loadedSessionToken
  if (!isLoadedSessionCurrent(sessionToken)) return reportChain
  // 入队前同步记入当前账本并捕获该实例：响应只结算这一实例，换号后旧 ACK 不会触及新账本；
  // 按序号结算，旧 ACK 不会卸下同集较新的待确认位置。
  const ledger = playbackLedger
  const stamp = ledger.record(sessionToken, episode.id, position, watched)
  reportChain = reportChain
    .catch(() => undefined)
    .then(async () => {
      if (!isLoadedSessionCurrent(stamp.token)) {
        ledger.settle(stamp, false)
        return
      }
      try {
        try {
          await sendProgress(stamp.episodeId, stamp.position, stamp.watched, stamp.token)
        } catch (e: unknown) {
          ledger.settle(stamp, false)
          throw e
        }
        ledger.settle(stamp, true)
        if (unmounted || !isLoadedSessionCurrent(sessionToken)) return
        // 服务端 watched 只会 0→1：已看上报成功即记为已确认，供之后（可能读到旧库的）加载结果取并集。
        if (watched) confirmedWatchedIds.add(episode.id)
        if (serial !== loadSerial) {
          // 切集后到达的旧集成功响应：仍是同一番剧且该集在当前列表中时，按集 ID 并入 watched=true；
          // 不写 position（可能旧于新页加载的进度）、不动 progressError，异番响应丢弃。
          if (watched && episode.anime_id === animeId.value && episodes.value.some((item) => item.id === episode.id)) {
            const existing = progressByEpisode.value.get(episode.id)
            if (!existing?.watched) updateProgressState(episode.id, existing?.position ?? 0, true)
          }
          return
        }
        // 服务端 UpsertProgress 的 watched 只会 0→1 不回退；本地覆写时也要取并集，
        // 否则回看（拖回 90% 之前）会错误地把已看状态覆写为未看。
        // 本组件已确认的手动标记同样并入，避免迟到的自动上报把已看降回未看。
        // position=0 只合并 watched，不抹掉已有正位置（与服务端 0 哨兵一致）。
        const existing = progressByEpisode.value.get(episode.id)
        updateProgressState(
          episode.id,
          position > 0 ? position : (existing?.position ?? 0),
          existing?.watched || watched || confirmedWatchedIds.has(episode.id),
        )
        progressError.value = ''
        onSaved?.()
      } catch (e: unknown) {
        if (serial !== loadSerial || !isLoadedSessionCurrent(sessionToken)) return
        progressError.value = e instanceof ApiError ? e.message : '播放进度保存失败'
      }
    })
  return reportChain
}

function stopMediaTokenRefresh() {
  if (mediaTokenRefreshTimer) {
    clearTimeout(mediaTokenRefreshTimer)
    mediaTokenRefreshTimer = undefined
  }
}

// 在票据过期前（剩余 5 分钟，最少 1 分钟）安排一次预刷新。
function scheduleMediaTokenRefresh(expiresAtMs: number) {
  stopMediaTokenRefresh()
  if (!Number.isFinite(expiresAtMs) || expiresAtMs <= Date.now()) return
  const delay = Math.max(60_000, expiresAtMs - Date.now() - mediaTokenRefreshMarginMs)
  mediaTokenRefreshTimer = setTimeout(() => {
    mediaTokenRefreshTimer = undefined
    void refreshMediaToken()
  }, delay)
}

// 重取媒体票据，并用新票据重载播放器（保留播放位置与字幕），
// 避免 12h 后票据过期导致播放中断。定时器与 video:error 两条路径共用。
async function refreshMediaToken() {
  if (mediaTokenRefreshInFlight || !player || !activeEpisode) return
  const serial = loadSerial
  const targetEpisodeId = episodeId.value
  mediaTokenRefreshInFlight = true
  try {
    const media = await requestMediaToken(targetEpisodeId)
    if (serial !== loadSerial || episodeId.value !== targetEpisodeId || !player || !activeEpisode) return
    const expiresAtMs = new Date(media.expires_at).getTime()
    scheduleMediaTokenRefresh(expiresAtMs)
    mediaTokenExpiresAt = expiresAtMs
    playerError.value = ''
    if (media.token === mediaToken.value) return

    const instance = player
    const episode = activeEpisode
    const resumeAt = Math.max(0, Math.floor(currentPosition.value) - 3)
    pendingResumeAfterReload = resumeAt
    pendingResumeShouldPlay = instance.playing
    const subtitleTrack = activeSubtitleTrack
    mediaToken.value = media.token
    // 必须用 switchQuality（内部等价 switchUrl(url, art.currentTime)）而非 switchUrl(url, 0)：
    // artplayer 内部在 switchUrl 时注册的 loadedmetadata 处理器晚于视图的处理器，
    // 按注册顺序后执行，会把 currentTime 覆写为 0 导致续期重载后跳回片头；
    // switchQuality 由 artplayer 自己在最后恢复为刷新前的播放位置。
    try {
      await instance.switchQuality(getStreamUrl(episode.id, media.token))
    } catch (e: unknown) {
      pendingResumeAfterReload = -1
      pendingResumeShouldPlay = false
      throw e
    }
    if (subtitleTrack !== null) {
      const label = subtitleTracks.value.find((track) => track.track_number === subtitleTrack)?.label ?? ''
      void instance.subtitle
        .switch(getSubtitleUrl(episode.id, subtitleTrack, media.token), {
          name: label,
          type: 'vtt',
        })
        .catch((e: unknown) => {
          playerError.value = e instanceof ApiError ? e.message : '字幕切换失败'
        })
    }
    playerError.value = ''
    statusMessage.value = '播放票据已续期'
  } catch (e: unknown) {
    pendingResumeAfterReload = -1
    pendingResumeShouldPlay = false
    if (serial === loadSerial) {
      playerError.value = e instanceof ApiError ? `${e.message}，请刷新页面后重试` : '媒体票据续期失败，请刷新页面后重试'
    }
  } finally {
    mediaTokenRefreshInFlight = false
  }
}

function destroyPlayer() {
  stopProgressTimer()
  stopMediaTokenRefresh()
  pendingResumeAfterReload = -1
  pendingResumeShouldPlay = false
  activeSubtitleTrack = null
  if (!player) return

  const oldPlayer = player
  const currentTime = Number.isFinite(oldPlayer.currentTime) ? oldPlayer.currentTime : 0
  if (activeEpisode && currentTime >= 1) {
    // 销毁时把最后播放位置上报服务端；卸载后的响应不写响应式状态，避免竞态写状态。
    const duration = Number.isFinite(oldPlayer.duration) ? oldPlayer.duration : 0
    const watched = duration > 0 && currentTime / duration >= 0.9
    // 走串行队列并沿用播放器创建时的加载序号（此时 loadSerial 已递增），按旧集响应处理。
    // 入队时同步记入旧会话账本（load 在此之后才更新 loadedSessionToken / 替换账本）。
    void enqueueProgressReport(activeEpisode, Math.max(0, Math.floor(currentTime)), watched, playerSerial)
  }
  player = null
  activeEpisode = null
  oldPlayer.destroy()
}

const emptySubtitleUrl = 'data:text/vtt;charset=utf-8,WEBVTT%0A%0A'

function isSubtitleFontSize(value: number): value is SubtitleFontSizeOption {
  return subtitleFontSizeOptions.some((option) => option.value === value)
}

function readSubtitleFontSize(): SubtitleFontSizeOption {
  const storedValue = Number(window.localStorage.getItem(subtitleFontSizeStorageKey))
  return isSubtitleFontSize(storedValue) ? storedValue : 20
}

function renderedSubtitleFontSize(instance: Artplayer) {
  if (!instance.fullscreen && !instance.fullscreenWeb) return subtitleFontSize.value

  const playerHeight = instance.template.$player.getBoundingClientRect().height
  const fullscreenScale = Math.min(
    subtitleFullscreenMaxScale,
    Math.max(1, playerHeight / subtitleFullscreenReferenceHeight),
  )
  return Math.round(subtitleFontSize.value * fullscreenScale)
}

function applySubtitleFontSize(instance: Artplayer) {
  instance.cssVar('--art-subtitle-font-size', `${renderedSubtitleFontSize(instance)}px`)
}

function scheduleSubtitleFontSize(instance: Artplayer) {
  window.requestAnimationFrame(() => {
    if (player === instance) applySubtitleFontSize(instance)
  })
}

function createSubtitleSizeControl() {
  return {
    name: 'subtitle-size',
    html: '字号',
    tooltip: '字幕字号',
    position: 'right' as const,
    selector: subtitleFontSizeOptions.map((option) => ({
      html: option.label,
      value: option.value,
      default: subtitleFontSize.value === option.value,
    })),
    onSelect(this: Artplayer, selector: { value?: number | string }) {
      const size = Number(selector.value)
      if (!isSubtitleFontSize(size)) return '字号'
      subtitleFontSize.value = size
      window.localStorage.setItem(subtitleFontSizeStorageKey, String(size))
      applySubtitleFontSize(this)
      return '字号'
    },
  }
}

function createSubtitleControl(episode: Episode) {
  const tracks = subtitleTracks.value
  return {
    name: 'subtitle',
    html: '字幕',
    tooltip: '字幕',
    position: 'right' as const,
    selector: [
      { html: '关闭字幕', value: 'off' },
      ...tracks.map((track, index) => ({
        html: escapeTrackLabel(track.label),
        value: track.track_number,
        default: index === 0,
      })),
    ],
    onSelect(this: Artplayer, selector: { value?: string | number }) {
      if (selector.value === 'off') {
        activeSubtitleTrack = null
        void this.subtitle.switch(emptySubtitleUrl, { name: '关闭字幕', type: 'vtt' })
        return '字幕'
      }
      const track = tracks.find((item) => item.track_number === Number(selector.value))
      if (!track) return '字幕'
      activeSubtitleTrack = track.track_number
      void this.subtitle.switch(getSubtitleUrl(episode.id, track.track_number, mediaToken.value), {
        name: track.label,
        type: 'vtt',
      })
      return '字幕'
    },
  }
}

// resumePosition：加载时按账本与 GET 选定的断点，创建时捕获，之后迟到的响应不再触发 seek。
function createPlayer(episode: Episode, resumePosition: number) {
  if (!playerContainer.value || !anime.value) return

  const defaultSubtitle = subtitleTracks.value[0]
  const instance = new Artplayer({
    container: playerContainer.value,
    url: getStreamUrl(episode.id, mediaToken.value),
    poster: anime.value.cover || undefined,
    theme: themeStore.accentColor,
    autoplay: false,
    playbackRate: false,
    pip: true,
    fullscreen: true,
    fullscreenWeb: true,
    setting: true,
    hotkey: true,
    mutex: true,
    playsInline: true,
    ...(defaultSubtitle
      ? {
          subtitle: {
            url: getSubtitleUrl(episode.id, defaultSubtitle.track_number, mediaToken.value),
            name: defaultSubtitle.label,
            type: 'vtt',
          },
        }
      : {}),
    controls: subtitleTracks.value.length
      ? [createSubtitleControl(episode), createSubtitleSizeControl()]
      : [],
  })

  player = instance
  activeEpisode = episode
  playerSerial = loadSerial
  activeSubtitleTrack = defaultSubtitle?.track_number ?? null
  instance.playbackRate = playbackRate.value
  applySubtitleFontSize(instance)
  instance.on('resize', () => scheduleSubtitleFontSize(instance))
  playerError.value = ''
  progressError.value = ''
  statusMessage.value = resumePosition > 0 ? '正在恢复播放位置' : '准备播放'

  instance.on('video:loadedmetadata', () => {
    if (player !== instance) return
    currentDuration.value = Number.isFinite(instance.duration) ? instance.duration : 0
    if (pendingResumeAfterReload >= 0) {
      // 媒体票据续期后的重载：恢复到刷新前的播放位置，而不是服务器保存的旧位置
      const resumePosition = Math.min(pendingResumeAfterReload, Math.max(0, currentDuration.value - 1))
      const shouldPlay = pendingResumeShouldPlay
      pendingResumeAfterReload = -1
      pendingResumeShouldPlay = false
      instance.currentTime = resumePosition
      currentPosition.value = resumePosition
      statusMessage.value = '播放票据已续期，继续播放'
      if (shouldPlay) void instance.play()
      return
    }
    // 只按 duration 夹紧，不再读取此刻的进度状态。
    if (resumePosition > 0 && currentDuration.value > 0) {
      const clampedPosition = Math.min(resumePosition, Math.max(0, currentDuration.value - 1))
      instance.currentTime = clampedPosition
      currentPosition.value = clampedPosition
      statusMessage.value = `已恢复到 ${formatTime(clampedPosition)}`
    }
  })

  instance.on('video:timeupdate', () => {
    if (player !== instance) return
    currentPosition.value = Number.isFinite(instance.currentTime) ? instance.currentTime : 0
    currentDuration.value = Number.isFinite(instance.duration) ? instance.duration : 0
  })

  instance.on('video:play', () => {
    if (player !== instance) return
    statusMessage.value = '播放中'
    startProgressTimer()
  })

  instance.on('video:pause', () => {
    if (player !== instance) return
    stopProgressTimer()
    // 等待保存时只显示播放状态，保存成功后才提示已保存（期间状态已被播放等覆盖则不改）。
    statusMessage.value = '已暂停'
    if (activeEpisode) {
      void queueProgressReport(instance, activeEpisode, false, () => {
        if (player === instance && statusMessage.value === '已暂停') statusMessage.value = '已暂停，进度已保存'
      })
    }
  })

  instance.on('video:ended', () => {
    if (player !== instance) return
    stopProgressTimer()
    currentPosition.value = currentDuration.value
    statusMessage.value = '本集播放完成'
    if (activeEpisode) {
      void queueProgressReport(instance, activeEpisode, true, () => {
        if (player === instance && statusMessage.value === '本集播放完成') statusMessage.value = '本集播放完成，已标记为已看'
      })
    }
  })

  instance.on('video:error', () => {
    if (player !== instance) return
    if (mediaTokenRefreshInFlight || pendingResumeAfterReload >= 0) {
      return
    }
    // 媒体票据过期（12h）后 stream 返回 200+JSON 错误体，视频解码失败触发 error。
    // 此时尝试重取票据并重载；票据仍在有效期内则按普通加载失败提示。
    if (
      mediaTokenExpiresAt > 0 &&
      Date.now() >= mediaTokenExpiresAt - 60_000 &&
      !mediaTokenRefreshInFlight
    ) {
      void refreshMediaToken()
      return
    }
    playerError.value = '视频加载失败，请检查视频文件或网络连接'
  })
}

function escapeTrackLabel(label: string) {
  return label
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

// 本组件已确认的手动标记与加载响应取 watched 并集（迟到的 GET 可能早于 POST 确认）。
// 仅合并响应所属番剧的集；position 仍以响应为准，缺席才用 0。
function mergeConfirmedWatched(progressMap: Map<number, AnimeProgress>, loadedEpisodes: Episode[]) {
  for (const episode of loadedEpisodes) {
    if (!confirmedWatchedIds.has(episode.id)) continue
    const existing = progressMap.get(episode.id)
    if (existing?.watched) continue
    progressMap.set(episode.id, {
      episode_id: episode.id,
      position: existing?.position ?? 0,
      watched: true,
      updated_at: existing?.updated_at ?? new Date().toISOString(),
    })
  }
  return progressMap
}

async function load() {
  const serial = ++loadSerial
  // 先销毁旧播放器（其最终保存仍绑定旧会话），再把本页会话更新为当前登录会话。
  destroyPlayer()
  const sessionToken = currentSessionToken()
  if (sessionToken !== loadedSessionToken) {
    // 会话变了：旧会话的已确认/在途标记不得带入新账号的页面。
    loadedSessionToken = sessionToken
    confirmedWatchedIds.clear()
    markingEpisodeIds.value = new Map()
    // 新会话整换账本：旧会话的待确认断点不带入；旧发送只结算它们捕获的旧实例。
    playbackLedger = new PlaybackLedger()
  }
  loading.value = true
  error.value = ''
  playerError.value = ''
  manualWatchedError.value = ''

  if (!Number.isInteger(animeId.value) || animeId.value <= 0 || !Number.isInteger(episodeId.value) || episodeId.value <= 0) {
    error.value = '无效的观看地址'
    loading.value = false
    return
  }

  // 先在当前账本上为目标集取读取栅栏，再并发 GET：GET 可能读到尚未落库的旧断点。
  const ledger = playbackLedger
  const targetEpisodeId = episodeId.value
  const readFence = ledger.beginRead(targetEpisodeId)
  try {
    const [currentAnime, currentEpisodes, progressList, availableSubtitleTracks, media] = await Promise.all([
      getAnime(animeId.value),
      listEpisodes(animeId.value),
      getAnimeProgress(animeId.value),
      getSubtitleTracks(episodeId.value).catch(() => []),
      requestMediaToken(episodeId.value),
    ])
    if (serial !== loadSerial) return

    anime.value = currentAnime
    episodes.value = currentEpisodes
    subtitleTracks.value = availableSubtitleTracks
    mediaToken.value = media.token
    mediaTokenExpiresAt = new Date(media.expires_at).getTime()
    scheduleMediaTokenRefresh(mediaTokenExpiresAt)
    const loadedProgress = mergeConfirmedWatched(
      new Map(progressList.map((progress) => [progress.episode_id, progress])),
      currentEpisodes,
    )
    const selectedEpisode = currentEpisodes.find((episode) => episode.id === targetEpisodeId)
    // 仅本次选中集按账本选断点（其他集以 GET 为准）；采用本地位置时同步到列表行，watched 仍取 GET 与已确认并集。
    const remoteProgress = selectedEpisode ? loadedProgress.get(selectedEpisode.id) : undefined
    const remotePosition = remoteProgress?.position ?? 0
    const resumePosition = selectedEpisode ? ledger.resume(selectedEpisode.id, readFence, remotePosition) : remotePosition
    if (selectedEpisode && resumePosition !== remotePosition) {
      loadedProgress.set(selectedEpisode.id, {
        episode_id: selectedEpisode.id,
        position: resumePosition,
        watched: remoteProgress?.watched ?? false,
        updated_at: remoteProgress?.updated_at ?? new Date().toISOString(),
      })
    }
    progressByEpisode.value = loadedProgress
    if (!selectedEpisode) {
      error.value = currentEpisodes.length ? '集数不存在' : '暂无可播放集数，请先扫描视频文件'
      loading.value = false
      return
    }

    loading.value = false
    await nextTick()
    if (serial !== loadSerial) return
    createPlayer(selectedEpisode, resumePosition)
  } catch (e: unknown) {
    if (serial !== loadSerial) return
    error.value = e instanceof ApiError ? e.message : '加载观看页失败'
    anime.value = null
    episodes.value = []
  } finally {
    if (serial === loadSerial) loading.value = false
  }
}

function navigateToEpisode(id: number) {
  if (id <= 0 || id === episodeId.value) return
  void router.push({ name: 'watch', params: { id: animeId.value, epId: id } })
}

function onEpisodeSelect(event: Event) {
  const value = Number((event.target as HTMLSelectElement).value)
  navigateToEpisode(value)
}

function onPlaybackRateSelect(event: Event) {
  const value = Number((event.target as HTMLSelectElement).value)
  if (![0.5, 1, 1.25, 1.5, 2].includes(value)) return
  playbackRate.value = value as PlaybackRateOption
  if (player) player.playbackRate = playbackRate.value
}

async function handleDownload() {
  const episode = currentEpisode.value
  if (!episode) return
  downloadError.value = ''
  try {
    await downloadEpisode(episode)
  } catch (e: unknown) {
    downloadError.value = e instanceof ApiError ? e.message : '下载失败'
  }
}

function manualWatchedErrorMessage(e: unknown) {
  if (e instanceof ApiError) {
    if (e.code === 1002) return '标记失败：该集已不存在，请刷新页面后重试'
    return `标记失败：${e.message}`
  }
  return '标记失败：网络异常或请求超时，请稍后重试'
}

// 只释放本次请求自己登记的在途条目；条目已被清空或被新登记取代时不动。
function releaseMarking(id: number, registration: symbol) {
  if (markingEpisodeIds.value.get(id) !== registration) return
  const next = new Map(markingEpisodeIds.value)
  next.delete(id)
  markingEpisodeIds.value = next
}

// 手动将当前集标为已看完：固定提交 position=0（服务端保留既有正断点，watched 取最大值），
// 不改变播放器位置/播放状态，不依赖自动上报链；请求错误在此消费，不抛给 UI。
async function markCurrentEpisodeWatched(): Promise<void> {
  const episode = currentEpisode.value
  if (unmounted || loading.value || !anime.value || !episode) return
  if (episode.anime_id !== animeId.value || !Number.isInteger(episode.id) || episode.id <= 0) return
  const id = episode.id
  if (confirmedWatchedIds.has(id) || progressByEpisode.value.get(id)?.watched) return
  if (markingEpisodeIds.value.has(id)) return

  // 绑定本页加载时的登录会话：发送前会话已变（如另一标签页换了账号）则不发请求、不写 UI。
  const sessionToken = loadedSessionToken
  if (!isLoadedSessionCurrent(sessionToken)) return

  const serial = loadSerial
  manualWatchedError.value = ''
  const registration = Symbol('mark')
  markingEpisodeIds.value = new Map(markingEpisodeIds.value).set(id, registration)
  try {
    await sendProgress(id, 0, true, sessionToken)
  } catch (e: unknown) {
    if (unmounted) return
    releaseMarking(id, registration)
    // 错误文案按加载序号隔离：切集后旧请求的失败不提示到新集；会话已变也不提示。
    if (serial === loadSerial && isLoadedSessionCurrent(sessionToken)) {
      manualWatchedError.value = manualWatchedErrorMessage(e)
    }
    return
  }
  if (unmounted) return
  const sessionChanged = !isLoadedSessionCurrent(sessionToken)
  releaseMarking(id, registration)
  // 会话已变：只释放在途标记，不确认已看、不写列表。
  if (sessionChanged) return
  confirmedWatchedIds.add(id)
  // 集 ID 全局唯一：仅当该集仍在当前已加载列表中才更新其行，切集/换番后不会写成别集状态。
  if (episodes.value.some((item) => item.id === id)) {
    const existing = progressByEpisode.value.get(id)
    updateProgressState(id, existing?.position ?? 0, true)
  }
}

function changeEpisode(offset: number) {
  const nextEpisode = episodes.value[currentIndex.value + offset]
  if (nextEpisode) navigateToEpisode(nextEpisode.id)
}

watch([animeId, episodeId], () => void load(), { immediate: true })

onBeforeUnmount(() => {
  unmounted = true
  ++loadSerial
  markingEpisodeIds.value = new Map()
  confirmedWatchedIds.clear()
  destroyPlayer()
})
</script>

<template>
  <section class="watch-page" aria-labelledby="watch-title">
    <p v-if="error" class="error-msg" role="alert">{{ error }}</p>
    <div v-if="loading" class="empty-state" aria-live="polite">加载观看页...</div>
    <div v-else-if="!anime || !currentEpisode" class="empty-state">
      <router-link :to="{ name: 'anime-detail', params: { id: animeId } }">返回番剧详情</router-link>
    </div>
    <template v-else>
      <header class="watch-heading">
        <div class="watch-title-block">
          <router-link class="back-link" :to="{ name: 'anime-detail', params: { id: animeId } }">返回番剧详情</router-link>
          <div class="watch-kicker-row">
            <p class="eyebrow">正在观看</p>
            <span class="watch-state">{{ currentStatus }}</span>
          </div>
          <h1 id="watch-title">{{ displayTitle }}</h1>
          <p class="watch-meta">第 {{ currentEpisode.ep_number }} 话 · 已观看 {{ watchedCount }}/{{ totalEpisodeCount }}</p>
        </div>
        <div class="watch-controls">
          <label class="episode-select-label">
            <span>切换集数</span>
            <select :value="episodeId" @change="onEpisodeSelect">
              <option v-for="episode in episodes" :key="episode.id" :value="episode.id">
                第 {{ episode.ep_number }} 话 · {{ episodeStatus(episode) }}
              </option>
            </select>
          </label>
          <label class="episode-select-label">
            <span>播放速度</span>
            <select :value="playbackRate" aria-label="播放速度" @change="onPlaybackRateSelect">
              <option :value="0.5">0.5x</option>
              <option :value="1">1x</option>
              <option :value="1.25">1.25x</option>
              <option :value="1.5">1.5x</option>
              <option :value="2">2x</option>
            </select>
          </label>
          <label class="episode-select-label">
            <span>观看状态</span>
            <button
              type="button"
              class="action-btn"
              data-testid="mark-episode-watched"
              :disabled="loading || !currentEpisode || currentProgress?.watched === true || isCurrentMarking"
              @click="markCurrentEpisodeWatched"
            >
              {{ markWatchedLabel }}
            </button>
          </label>
          <label class="episode-select-label">
            <span>下载本集</span>
            <button type="button" class="action-btn" :disabled="loading || !currentEpisode || downloadingId === episodeId" @click="handleDownload">
              {{ downloadingId === episodeId ? '下载中...' : '下载' }}
            </button>
          </label>
        </div>
      </header>

      <div class="watch-layout">
        <section class="player-column" aria-labelledby="player-region-title">
          <h2 id="player-region-title" class="visually-hidden">视频播放器</h2>
          <div class="player-shell">
            <div ref="playerContainer" class="player-container" role="region" aria-label="视频播放器"></div>
            <div class="player-status" aria-live="polite">
              <span class="status-message">{{ statusMessage }}</span>
              <span class="status-time">{{ formatTime(currentPosition) }} / {{ formatTime(currentDuration) }}</span>
            </div>
          </div>
          <p v-if="playerError" class="error-msg" role="alert">{{ playerError }}</p>
          <p v-if="downloadError" class="error-msg" role="alert">{{ downloadError }}</p>
          <p v-if="progressError" class="progress-error" role="alert">{{ progressError }}</p>
          <p v-if="manualWatchedError" class="progress-error" role="alert" data-testid="mark-episode-watched-error">{{ manualWatchedError }}</p>
        </section>

        <aside class="episode-panel" aria-label="集数列表">
          <div class="episode-panel-heading">
            <div>
              <p class="panel-kicker">Episodes</p>
              <h2>集数列表</h2>
            </div>
            <span>{{ watchedCount }}/{{ totalEpisodeCount }} 已看</span>
          </div>
          <div class="episode-list">
            <button
              v-for="episode in episodes"
              :key="episode.id"
              type="button"
              class="episode-item"
              :class="{ active: episode.id === episodeId }"
              @click="navigateToEpisode(episode.id)"
            >
              <span>第 {{ episode.ep_number }} 话</span>
              <span class="episode-state" :class="`state-${episodeStatus(episode)}`">{{ episodeStatus(episode) }}</span>
            </button>
          </div>
        </aside>
      </div>

      <nav class="watch-navigation" aria-label="集数导航">
        <button type="button" class="action-btn" :disabled="currentIndex <= 0" @click="changeEpisode(-1)">上一集</button>
        <router-link class="action-btn" :to="{ name: 'anime-detail', params: { id: animeId } }">详情</router-link>
        <button type="button" class="action-btn" :disabled="currentIndex < 0 || currentIndex >= episodes.length - 1" @click="changeEpisode(1)">下一集</button>
      </nav>
    </template>
  </section>
</template>

<style scoped>
.watch-page { max-width: 1320px; margin: 0 auto; padding-bottom: 32px; }
.watch-heading { display: grid; grid-template-columns: minmax(0, 1fr) auto; align-items: end; gap: 28px; padding: 8px 0 28px; border-bottom: 1px solid var(--border-color); }
.watch-title-block { min-width: 0; }
.back-link { display: inline-flex; min-height: 40px; align-items: center; margin-bottom: 14px; color: var(--text-secondary); font-size: 13px; text-decoration: none; }
.back-link:hover { color: var(--accent-color); }
.watch-kicker-row { display: flex; align-items: center; gap: 10px; }
.watch-kicker-row .eyebrow { margin-bottom: 0; }
.watch-state { padding: 5px 9px; border: 1px solid var(--accent-soft-border); border-radius: 999px; background: var(--accent-glow); color: var(--accent-color); font-size: 12px; }
h1 { max-width: 860px; margin-top: 12px; color: var(--text-color); font-size: 36px; font-weight: 700; line-height: 1.15; overflow-wrap: anywhere; }
.watch-meta { margin-top: 8px; color: var(--text-secondary); font-size: 14px; }
.watch-controls { display: flex; flex-wrap: wrap; justify-content: flex-end; gap: 10px; }
.episode-select-label { display: flex; min-width: 190px; flex-direction: column; gap: 7px; color: var(--text-secondary); font-size: 12px; font-weight: 600; }
.episode-select-label select { min-height: 46px; padding: 0 12px; border: 1px solid var(--border-strong-color); border-radius: var(--radius-sm); background: var(--surface-color); color: var(--text-color); outline: none; cursor: pointer; transition: border-color 180ms ease-out, box-shadow 180ms ease-out; }
.episode-select-label select:focus { border-color: var(--accent-color); box-shadow: 0 0 0 4px var(--accent-glow); }
.watch-layout { display: grid; grid-template-columns: minmax(0, 1fr) 300px; gap: 20px; align-items: start; padding-top: 28px; }
.player-column { min-width: 0; }
.player-shell { overflow: hidden; border: 1px solid var(--border-color); border-radius: var(--radius-md); background: var(--surface-color); box-shadow: var(--shadow-lg); }
.player-container { width: 100%; aspect-ratio: 16 / 9; min-height: 260px; overflow: hidden; background: var(--player-bg); }
.player-status { display: flex; justify-content: space-between; gap: 12px; padding: 12px 16px; border-top: 1px solid var(--border-color); color: var(--text-secondary); font-size: 13px; }
.status-message { color: var(--text-color); }
.status-time { color: var(--text-muted-color); font-variant-numeric: tabular-nums; }
.progress-error { margin-top: 10px; color: var(--danger-color); font-size: 13px; }
.episode-panel { min-width: 0; overflow: hidden; border: 1px solid var(--border-color); border-radius: var(--radius-md); background: var(--surface-color); box-shadow: var(--shadow-sm); }
.episode-panel-heading { display: flex; align-items: end; justify-content: space-between; gap: 8px; padding: 16px; border-bottom: 1px solid var(--border-color); }
.panel-kicker { margin-bottom: 4px; color: var(--text-muted-color); font-size: 10px; font-weight: 700; text-transform: uppercase; }
.episode-panel-heading h2 { color: var(--text-color); font-size: 18px; }
.episode-panel-heading > span { color: var(--text-secondary); font-size: 12px; white-space: nowrap; }
.episode-list { max-height: 548px; overflow-y: auto; padding: 8px; }
.episode-item { display: flex; width: 100%; min-height: 48px; align-items: center; justify-content: space-between; gap: 8px; padding: 8px 10px; border: 1px solid transparent; border-radius: var(--radius-sm); background: transparent; color: var(--text-color); text-align: left; cursor: pointer; transition: background-color 180ms ease-out, border-color 180ms ease-out; }
.episode-item:hover { background: var(--surface-hover); }
.episode-item.active { border-color: var(--primary-soft-border); background: var(--primary-soft-bg); }
.episode-state { flex: 0 0 auto; font-size: 12px; }
.state-已看 { color: var(--success-color); }
.state-进行中 { color: var(--warning-color); }
.state-未看 { color: var(--text-muted-color); }
.watch-navigation { display: flex; justify-content: space-between; gap: 10px; margin-top: 18px; }
.watch-navigation .action-btn { min-width: 96px; }
@media (max-width: 920px) { .watch-layout { grid-template-columns: minmax(0, 1fr); } .episode-panel { order: 2; } .episode-list { display: grid; max-height: 280px; grid-template-columns: repeat(auto-fill, minmax(140px, 1fr)); } }
@media (max-width: 640px) { .watch-heading { grid-template-columns: 1fr; gap: 18px; } .watch-controls { justify-content: stretch; } .episode-select-label { min-width: 0; flex: 1; } h1 { font-size: 30px; } .player-container { min-height: 190px; } .player-status { align-items: flex-start; flex-direction: column; gap: 4px; } .watch-navigation .action-btn { min-width: 0; flex: 1; padding-inline: 8px; } }
</style>
