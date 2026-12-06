import { flushPromises, mount } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { nextTick } from 'vue'

import { ApiError, TOKEN_STORAGE_KEY } from '../api'
import WatchView from './WatchView.vue'

const mocks = vi.hoisted(() => ({
  route: null as { params: { id: string; epId: string } } | null,
  push: vi.fn(),
  getAnime: vi.fn(),
  listEpisodes: vi.fn(),
  getAnimeProgress: vi.fn(),
  reportProgress: vi.fn(),
  getSubtitleTracks: vi.fn(),
  requestMediaToken: vi.fn(),
  artOptions: [] as Array<Record<string, unknown>>,
  artOn: [] as Array<{ event: string; handler: () => void }>,
  switchQuality: vi.fn(async (_url: string) => undefined),
  lastPlayer: null as {
    currentTime: number
    emit: (event: string) => void
  } | null,
  destroy: vi.fn(),
}))

vi.mock('vue-router', async () => {
  const vue = await vi.importActual<typeof import('vue')>('vue')
  const route = vue.reactive({ params: { id: '1', epId: '3' } })
  mocks.route = route
  return {
    useRoute: () => route,
    useRouter: () => ({ push: mocks.push }),
  }
})

vi.mock('../api/anime', () => ({
  getAnime: mocks.getAnime,
  listEpisodes: mocks.listEpisodes,
}))

vi.mock('../api/progress', () => ({
  getAnimeProgress: mocks.getAnimeProgress,
  reportProgress: mocks.reportProgress,
}))

vi.mock('../api/episode', () => ({
  getStreamUrl: (episodeId: number, token: string) =>
    `/api/episodes/${episodeId}/stream?media_token=${encodeURIComponent(token)}`,
  getSubtitleTracks: mocks.getSubtitleTracks,
  getSubtitleUrl: (episodeId: number, track: number, token: string) =>
    `/api/episodes/${episodeId}/subtitles?track=${track}&media_token=${encodeURIComponent(token)}`,
  buildDownloadUrl: (episodeId: number, token: string) =>
    `/api/episodes/${episodeId}/download?media_token=${encodeURIComponent(token)}`,
  requestMediaToken: mocks.requestMediaToken,
}))

vi.mock('artplayer', () => ({
  default: class MockArtplayer {
    playing = false
    currentTime = 0
    duration = 0
    playbackRate = 1
    fullscreen = false
    fullscreenWeb = false
    template = {
      $player: {
        getBoundingClientRect: () => ({ height: 540 }),
      },
    }
    subtitle = {
      switch: vi.fn(async () => undefined),
    }
    private handlers = new Map<string, Array<() => void>>()

    constructor(options: Record<string, unknown>) {
      mocks.artOptions.push(options)
      mocks.lastPlayer = this
    }

    cssVar(_name: string, _value: string) {}
    on(event: string, handler: () => void) {
      mocks.artOn.push({ event, handler })
      const list = this.handlers.get(event) ?? []
      list.push(handler)
      this.handlers.set(event, list)
    }
    emit(event: string) {
      for (const handler of this.handlers.get(event) ?? []) {
        handler()
      }
    }
    async switchQuality(url: string) {
      return mocks.switchQuality(url)
    }
    destroy() {
      mocks.destroy()
    }
  },
}))

function deferred<T>() {
  let resolve!: (value: T) => void
  let reject!: (reason?: unknown) => void
  const promise = new Promise<T>((resolvePromise, rejectPromise) => {
    resolve = resolvePromise
    reject = rejectPromise
  })
  return { promise, resolve, reject }
}

function mountWatch() {
  const pinia = createPinia()
  setActivePinia(pinia)
  return mount(WatchView, {
    global: {
      plugins: [pinia],
      stubs: { RouterLink: true },
    },
  })
}

describe('WatchView media token flow', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    mocks.artOptions.length = 0
    mocks.artOn.length = 0
    mocks.lastPlayer = null
    mocks.route!.params.id = '1'
    mocks.route!.params.epId = '3'
    mocks.getAnime.mockResolvedValue({
      id: 1,
      title: 'Test Anime',
      title_cn: '',
      bangumi_id: 1,
      cover: '',
      summary: '',
      ep_count: 2,
      file_path: '.',
      created_at: '',
    })
    mocks.listEpisodes.mockResolvedValue([
      { id: 3, anime_id: 1, ep_number: 1, title: '', file_path: 'ep1.mp4', duration: 0 },
      { id: 7, anime_id: 1, ep_number: 2, title: '', file_path: 'ep2.mp4', duration: 0 },
    ])
    mocks.getAnimeProgress.mockResolvedValue([])
    mocks.reportProgress.mockResolvedValue(undefined)
    mocks.getSubtitleTracks.mockResolvedValue([])
    mocks.requestMediaToken.mockImplementation(async (episodeId: number) => ({
      token: `media-${episodeId}`,
      expires_at: new Date(Date.now() + 12 * 3600_000).toISOString(),
    }))
  })

  it('creates the player with a fresh token for the selected episode', async () => {
    const wrapper = mountWatch()
    await flushPromises()

    expect(mocks.requestMediaToken).toHaveBeenCalledWith(3)
    expect(mocks.artOptions).toHaveLength(1)
    expect(mocks.artOptions[0]?.url).toBe('/api/episodes/3/stream?media_token=media-3')
    wrapper.unmount()
  })

  it('does not create a player when media-token issuance fails', async () => {
    mocks.requestMediaToken.mockRejectedValueOnce(new Error('ticket failed'))
    const wrapper = mountWatch()
    await flushPromises()

    expect(mocks.artOptions).toHaveLength(0)
    expect(wrapper.text()).toContain('加载观看页失败')
    wrapper.unmount()
  })

  it('ignores a late token response after switching episodes', async () => {
    const first = deferred<{ token: string; expires_at: string }>()
    mocks.requestMediaToken
      .mockImplementationOnce(() => first.promise)
      .mockResolvedValueOnce({ token: 'media-7', expires_at: '2026-08-11T00:00:00Z' })

    const wrapper = mountWatch()
    await nextTick()
    expect(mocks.requestMediaToken).toHaveBeenCalledWith(3)

    mocks.route!.params.epId = '7'
    await nextTick()
    await flushPromises()
    expect(mocks.requestMediaToken).toHaveBeenCalledWith(7)
    expect(mocks.artOptions).toHaveLength(1)
    expect(mocks.artOptions[0]?.url).toBe('/api/episodes/7/stream?media_token=media-7')

    first.resolve({ token: 'late-media-3', expires_at: '2026-08-11T00:00:00Z' })
    await flushPromises()
    expect(mocks.artOptions).toHaveLength(1)
    wrapper.unmount()
  })

  it('records artplayer on() and implements switchQuality', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    expect(mocks.artOn.some((item) => item.event === 'video:error')).toBe(true)
    expect(typeof mocks.lastPlayer?.emit).toBe('function')
    await mocks.lastPlayer?.emit('video:error')
    expect(mocks.switchQuality).toHaveBeenCalledTimes(0)
    wrapper.unmount()
  })

  it('ignores video:error while a token refresh is in flight', async () => {
    const refresh = deferred<{ token: string; expires_at: string }>()
    mocks.requestMediaToken
      .mockResolvedValueOnce({ token: 'media-3', expires_at: new Date(Date.now() + 30_000).toISOString() })
      .mockImplementationOnce(() => refresh.promise)

    const wrapper = mountWatch()
    await flushPromises()
    mocks.lastPlayer?.emit('video:error')
    await flushPromises()
    expect(wrapper.text()).not.toContain('视频加载失败')

    mocks.lastPlayer?.emit('video:error')
    await flushPromises()
    expect(wrapper.text()).not.toContain('视频加载失败')

    refresh.resolve({ token: 'media-3-next', expires_at: new Date(Date.now() + 12 * 3600_000).toISOString() })
    await flushPromises()
    expect(mocks.switchQuality).toHaveBeenCalled()
    expect(wrapper.text()).not.toContain('视频加载失败')
    wrapper.unmount()
  })

  it('ignores video:error while pendingResumeAfterReload is set', async () => {
    mocks.requestMediaToken
      .mockResolvedValueOnce({ token: 'media-3', expires_at: new Date(Date.now() + 30_000).toISOString() })
      .mockResolvedValueOnce({ token: 'media-3-next', expires_at: new Date(Date.now() + 12 * 3600_000).toISOString() })

    const wrapper = mountWatch()
    await flushPromises()
    mocks.lastPlayer!.currentTime = 40
    mocks.lastPlayer?.emit('video:error')
    await flushPromises()
    expect(mocks.switchQuality).toHaveBeenCalled()

    mocks.lastPlayer?.emit('video:error')
    await flushPromises()
    expect(wrapper.text()).not.toContain('视频加载失败')
    wrapper.unmount()
  })

  it('resets pending resume when switchQuality fails', async () => {
    mocks.switchQuality.mockRejectedValueOnce(new Error('switch failed'))
    mocks.requestMediaToken
      .mockResolvedValueOnce({ token: 'media-3', expires_at: new Date(Date.now() + 30_000).toISOString() })
      .mockResolvedValueOnce({ token: 'media-3-next', expires_at: new Date(Date.now() + 12 * 3600_000).toISOString() })

    const wrapper = mountWatch()
    await flushPromises()
    mocks.lastPlayer?.emit('video:error')
    await flushPromises()
    expect(wrapper.text()).toContain('媒体票据续期失败')

    mocks.requestMediaToken.mockResolvedValueOnce({
      token: 'media-3',
      expires_at: new Date(Date.now() + 12 * 3600_000).toISOString(),
    })
    mocks.lastPlayer?.emit('video:error')
    await flushPromises()
    expect(wrapper.text()).toContain('视频加载失败')
    wrapper.unmount()
  })

  it('skips progress report on destroy when currentTime is under 1s', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    mocks.lastPlayer!.currentTime = 0.4
    wrapper.unmount()
    await flushPromises()
    expect(mocks.reportProgress).not.toHaveBeenCalled()
  })

  it('escapes subtitle track labels only in html assignment', async () => {
    mocks.getSubtitleTracks.mockResolvedValue([
      { track_number: 1, label: 'zh & <b>x</b>' },
    ])
    const wrapper = mountWatch()
    await flushPromises()
    const controls = mocks.artOptions[0]?.controls as Array<{ selector?: Array<{ html?: string }> }>
    const html = controls?.[0]?.selector?.[1]?.html
    expect(html).toBe('zh &amp; &lt;b&gt;x&lt;/b&gt;')
    expect(html).not.toBe('zh & <b>x</b>')
    wrapper.unmount()
  })

  it('creates the player without a subtitle key when the episode has no subtitle tracks', async () => {
    mocks.getSubtitleTracks.mockResolvedValue([])
    const wrapper = mountWatch()
    await flushPromises()

    expect(wrapper.text()).not.toContain('加载观看页失败')
    expect(mocks.artOptions).toHaveLength(1)
    expect('subtitle' in (mocks.artOptions[0] ?? {})).toBe(false)
    expect(mocks.artOptions[0]?.controls).toEqual([])
    wrapper.unmount()
  })
})

describe('WatchView manual watched', () => {
  type ProgressRow = { episode_id: number; position: number; watched: boolean; updated_at: string }

  function progressRow(episodeId: number, position: number, watched: boolean): ProgressRow {
    return { episode_id: episodeId, position, watched, updated_at: '2026-01-01T00:00:00Z' }
  }

  function markButton(wrapper: ReturnType<typeof mountWatch>) {
    return wrapper.get('[data-testid="mark-episode-watched"]')
  }

  function episodeRowState(wrapper: ReturnType<typeof mountWatch>, index: number) {
    return wrapper.findAll('.episode-item')[index]?.find('.episode-state').text()
  }

  function progressMap(wrapper: ReturnType<typeof mountWatch>) {
    return (wrapper.vm as unknown as { progressByEpisode: Map<number, ProgressRow> }).progressByEpisode
  }

  async function switchRoute(epId: string, id = '1') {
    mocks.route!.params.id = id
    mocks.route!.params.epId = epId
    await nextTick()
    await flushPromises()
  }

  beforeEach(() => {
    vi.clearAllMocks()
    mocks.artOptions.length = 0
    mocks.artOn.length = 0
    mocks.lastPlayer = null
    mocks.route!.params.id = '1'
    mocks.route!.params.epId = '3'
    mocks.getAnime.mockImplementation(async (id: number) => ({
      id,
      title: `Test Anime ${id}`,
      title_cn: '',
      bangumi_id: 1,
      cover: '',
      summary: '',
      ep_count: 2,
      file_path: '.',
      created_at: '',
    }))
    mocks.listEpisodes.mockImplementation(async (id: number) =>
      id === 2
        ? [{ id: 9, anime_id: 2, ep_number: 1, title: '', file_path: 'b1.mp4', duration: 0 }]
        : [
            { id: 3, anime_id: 1, ep_number: 1, title: '', file_path: 'ep1.mp4', duration: 0 },
            { id: 7, anime_id: 1, ep_number: 2, title: '', file_path: 'ep2.mp4', duration: 0 },
          ],
    )
    mocks.getAnimeProgress.mockResolvedValue([])
    mocks.reportProgress.mockResolvedValue(undefined)
    mocks.getSubtitleTracks.mockResolvedValue([])
    mocks.requestMediaToken.mockImplementation(async (episodeId: number) => ({
      token: `media-${episodeId}`,
      expires_at: new Date(Date.now() + 12 * 3600_000).toISOString(),
    }))
  })

  it('sends one position=0 request, ignores repeat clicks and updates badge, list and count after ACK', async () => {
    mocks.getAnimeProgress.mockResolvedValue([progressRow(3, 73, false)])
    const ack = deferred<void>()
    mocks.reportProgress.mockImplementationOnce(() => ack.promise)
    const wrapper = mountWatch()
    await flushPromises()
    mocks.lastPlayer!.currentTime = 40

    const button = markButton(wrapper)
    expect(button.text()).toBe('标为已看完')
    expect(button.attributes('disabled')).toBeUndefined()
    expect(wrapper.find('.watch-controls [data-testid="mark-episode-watched"]').exists()).toBe(true)
    expect(wrapper.find('.watch-state').text()).toBe('进行中')

    await button.trigger('click')
    await button.trigger('click')
    await nextTick()
    expect(mocks.reportProgress).toHaveBeenCalledTimes(1)
    expect(mocks.reportProgress).toHaveBeenCalledWith(3, 0, true)
    expect(button.text()).toBe('标记中…')
    expect(button.attributes('disabled')).toBeDefined()

    ack.resolve()
    await flushPromises()
    expect(button.text()).toBe('已看完')
    expect(button.attributes('disabled')).toBeDefined()
    expect(wrapper.find('.watch-state').text()).toBe('已看')
    expect(episodeRowState(wrapper, 0)).toBe('已看')
    expect(episodeRowState(wrapper, 1)).toBe('未看')
    expect(wrapper.find('.watch-meta').text()).toContain('已观看 1/2')
    expect(wrapper.find('.episode-panel-heading > span').text()).toBe('1/2 已看')
    expect(wrapper.find('[data-testid="mark-episode-watched-error"]').exists()).toBe(false)
    // 保留既有进度图中的 position；播放器未重建、未销毁、位置不变
    expect(progressMap(wrapper).get(3)).toMatchObject({ position: 73, watched: true })
    expect(mocks.artOptions).toHaveLength(1)
    expect(mocks.destroy).not.toHaveBeenCalled()
    expect(mocks.requestMediaToken).toHaveBeenCalledTimes(1)
    expect(mocks.lastPlayer!.currentTime).toBe(40)

    await button.trigger('click')
    expect(mocks.reportProgress).toHaveBeenCalledTimes(1)
    wrapper.unmount()
  })

  it('uses position 0 for an episode without a progress row', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    await markButton(wrapper).trigger('click')
    await flushPromises()
    expect(mocks.reportProgress).toHaveBeenCalledWith(3, 0, true)
    expect(progressMap(wrapper).get(3)).toMatchObject({ position: 0, watched: true })
    wrapper.unmount()
  })

  it('does not send a request when the episode is already watched on the server', async () => {
    mocks.getAnimeProgress.mockResolvedValue([progressRow(3, 120, true)])
    const wrapper = mountWatch()
    await flushPromises()
    const button = markButton(wrapper)
    expect(button.text()).toBe('已看完')
    expect(button.attributes('disabled')).toBeDefined()
    await button.trigger('click')
    expect(mocks.reportProgress).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('shows a readable error on failure and allows retry', async () => {
    mocks.reportProgress
      .mockRejectedValueOnce(new Error('network down'))
      .mockRejectedValueOnce(new ApiError(1002, '剧集不存在'))
      .mockResolvedValueOnce(undefined)
    const wrapper = mountWatch()
    await flushPromises()
    const button = markButton(wrapper)

    await button.trigger('click')
    await flushPromises()
    expect(wrapper.get('[data-testid="mark-episode-watched-error"]').text()).toContain('标记失败')
    expect(button.text()).toBe('标为已看完')
    expect(button.attributes('disabled')).toBeUndefined()
    expect(wrapper.find('.watch-state').text()).toBe('未看')

    await button.trigger('click')
    await flushPromises()
    expect(wrapper.get('[data-testid="mark-episode-watched-error"]').text()).toContain('已不存在')
    expect(button.attributes('disabled')).toBeUndefined()
    // 业务码 1002 不切到别集
    expect(mocks.push).not.toHaveBeenCalled()

    await button.trigger('click')
    await flushPromises()
    expect(mocks.reportProgress).toHaveBeenCalledTimes(3)
    expect(wrapper.find('[data-testid="mark-episode-watched-error"]').exists()).toBe(false)
    expect(button.text()).toBe('已看完')
    wrapper.unmount()
  })

  it('late success for episode A updates only A row and never marks B watched', async () => {
    const ack = deferred<void>()
    mocks.reportProgress.mockImplementationOnce(() => ack.promise)
    const wrapper = mountWatch()
    await flushPromises()
    await markButton(wrapper).trigger('click')

    await switchRoute('7')
    expect(wrapper.find('.watch-state').text()).toBe('未看')
    expect(markButton(wrapper).text()).toBe('标为已看完')
    expect(markButton(wrapper).attributes('disabled')).toBeUndefined()

    ack.resolve()
    await flushPromises()
    expect(wrapper.find('.watch-state').text()).toBe('未看')
    expect(markButton(wrapper).text()).toBe('标为已看完')
    expect(episodeRowState(wrapper, 0)).toBe('已看')
    expect(episodeRowState(wrapper, 1)).toBe('未看')
    expect(wrapper.find('.watch-meta').text()).toContain('已观看 1/2')

    // 回到 A：即使 GET 仍返回未看，也取已确认的并集
    mocks.getAnimeProgress.mockResolvedValue([progressRow(3, 0, false)])
    await switchRoute('3')
    expect(wrapper.find('.watch-state').text()).toBe('已看')
    expect(markButton(wrapper).text()).toBe('已看完')
    wrapper.unmount()
  })

  it('late failure for episode A is not shown on B nor after returning to A', async () => {
    const ack = deferred<void>()
    mocks.reportProgress.mockImplementationOnce(() => ack.promise)
    const wrapper = mountWatch()
    await flushPromises()
    await markButton(wrapper).trigger('click')

    await switchRoute('7')
    ack.reject(new Error('timeout'))
    await flushPromises()
    expect(wrapper.find('[data-testid="mark-episode-watched-error"]').exists()).toBe(false)
    expect(markButton(wrapper).text()).toBe('标为已看完')
    expect(wrapper.find('.watch-state').text()).toBe('未看')

    await switchRoute('3')
    expect(wrapper.find('[data-testid="mark-episode-watched-error"]').exists()).toBe(false)
    expect(markButton(wrapper).text()).toBe('标为已看完')
    expect(markButton(wrapper).attributes('disabled')).toBeUndefined()
    wrapper.unmount()
  })

  it('keeps A in flight when returning to A before the response arrives', async () => {
    const ack = deferred<void>()
    mocks.reportProgress.mockImplementationOnce(() => ack.promise)
    const wrapper = mountWatch()
    await flushPromises()
    await markButton(wrapper).trigger('click')
    await switchRoute('7')
    await switchRoute('3')
    expect(markButton(wrapper).text()).toBe('标记中…')
    await markButton(wrapper).trigger('click')
    expect(mocks.reportProgress).toHaveBeenCalledTimes(1)
    ack.resolve()
    await flushPromises()
    expect(markButton(wrapper).text()).toBe('已看完')
    wrapper.unmount()
  })

  it('does not write a late response of anime A into another anime page', async () => {
    const ack = deferred<void>()
    mocks.reportProgress.mockImplementationOnce(() => ack.promise)
    const wrapper = mountWatch()
    await flushPromises()
    await markButton(wrapper).trigger('click')

    await switchRoute('9', '2')
    expect(wrapper.find('.watch-state').text()).toBe('未看')
    ack.resolve()
    await flushPromises()
    expect(wrapper.find('.watch-state').text()).toBe('未看')
    expect(progressMap(wrapper).has(3)).toBe(false)
    expect(wrapper.find('.watch-meta').text()).toContain('已观看 0/2')
    expect(markButton(wrapper).text()).toBe('标为已看完')
    wrapper.unmount()
  })

  it('a late auto report with watched=false does not downgrade a manually confirmed episode', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    const lateAuto = deferred<void>()
    mocks.lastPlayer!.currentTime = 30
    mocks.reportProgress.mockImplementationOnce(() => lateAuto.promise)
    mocks.lastPlayer!.emit('video:pause')
    // 自动上报链先发出（占用 lateAuto），之后再点手动标记
    await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 30, false))
    await markButton(wrapper).trigger('click')
    await flushPromises()
    expect(mocks.reportProgress).toHaveBeenCalledWith(3, 0, true)
    expect(wrapper.find('.watch-state').text()).toBe('已看')

    lateAuto.resolve()
    await flushPromises()
    expect(wrapper.find('.watch-state').text()).toBe('已看')
    expect(progressMap(wrapper).get(3)).toMatchObject({ watched: true })

    // 手动确认后，之后到达的自动上报同样不降级
    mocks.lastPlayer!.currentTime = 12
    mocks.lastPlayer!.emit('video:pause')
    await flushPromises()
    expect(progressMap(wrapper).get(3)).toMatchObject({ position: 12, watched: true })
    expect(wrapper.find('.watch-state').text()).toBe('已看')
    wrapper.unmount()
  })

  it('discards an auto report response that arrives after switching episodes', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    const lateAuto = deferred<void>()
    mocks.lastPlayer!.currentTime = 30
    mocks.reportProgress.mockImplementationOnce(() => lateAuto.promise)
    mocks.lastPlayer!.emit('video:pause')
    await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 30, false))

    await switchRoute('7')
    expect(episodeRowState(wrapper, 0)).toBe('未看')
    lateAuto.resolve()
    await flushPromises()
    // 旧 loadSerial 的响应不得写入当前页面状态（否则 A 行会变成「进行中」）
    expect(episodeRowState(wrapper, 0)).toBe('未看')
    expect(progressMap(wrapper).has(3)).toBe(false)
    wrapper.unmount()
  })

  it('applies a late watched auto report of the previous episode after switching within the same anime', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    const lateEnded = deferred<void>()
    mocks.lastPlayer!.currentTime = 1400
    mocks.reportProgress.mockImplementationOnce(() => lateEnded.promise)
    mocks.lastPlayer!.emit('video:ended')
    await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 1400, true))

    // 新页面先读到旧进度（A 仍未看），随后 A 的保存才成功
    mocks.getAnimeProgress.mockResolvedValue([progressRow(3, 900, false)])
    await switchRoute('7')
    expect(episodeRowState(wrapper, 0)).toBe('进行中')
    lateEnded.resolve()
    await flushPromises()
    expect(episodeRowState(wrapper, 0)).toBe('已看')
    expect(progressMap(wrapper).get(3)).toMatchObject({ watched: true, position: 900 })
    expect(wrapper.find('.watch-meta').text()).toContain('已观看 1/2')
    // 当前集 B 不被写成已看，也不显示旧集的状态/错误
    expect(wrapper.find('.watch-state').text()).toBe('未看')
    expect(episodeRowState(wrapper, 1)).toBe('未看')
    expect(markButton(wrapper).text()).toBe('标为已看完')
    expect(wrapper.find('.progress-error').exists()).toBe(false)
    wrapper.unmount()
  })

  it('keeps a watched auto report confirmed before the new page progress load resolves', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    const lateEnded = deferred<void>()
    mocks.lastPlayer!.currentTime = 1400
    mocks.reportProgress.mockImplementationOnce(() => lateEnded.promise)
    mocks.lastPlayer!.emit('video:ended')
    await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 1400, true))

    const staleProgress = deferred<ProgressRow[]>()
    mocks.getAnimeProgress.mockImplementationOnce(() => staleProgress.promise)
    mocks.route!.params.epId = '7'
    await nextTick()
    lateEnded.resolve()
    await flushPromises()
    // 新页的进度请求在保存之前读库，返回旧的未看结果，不得覆盖已确认的已看
    staleProgress.resolve([progressRow(3, 900, false)])
    await flushPromises()
    expect(mocks.getAnimeProgress).toHaveBeenCalledTimes(2)
    expect(progressMap(wrapper).get(3)).toMatchObject({ watched: true, position: 900 })
    expect(episodeRowState(wrapper, 0)).toBe('已看')
    expect(wrapper.find('.watch-meta').text()).toContain('已观看 1/2')
    expect(wrapper.find('.watch-state').text()).toBe('未看')
    wrapper.unmount()
  })

  it('does not show a late auto report failure of the previous episode on the new page', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    const lateEnded = deferred<void>()
    mocks.lastPlayer!.currentTime = 1400
    mocks.reportProgress.mockImplementationOnce(() => lateEnded.promise)
    mocks.lastPlayer!.emit('video:ended')
    await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 1400, true))

    await switchRoute('7')
    lateEnded.reject(new ApiError(5000, 'save failed'))
    await flushPromises()
    expect(wrapper.find('.progress-error').exists()).toBe(false)
    expect(episodeRowState(wrapper, 0)).toBe('未看')
    expect(progressMap(wrapper).has(3)).toBe(false)
    wrapper.unmount()
  })

  it('discards a late watched auto report of anime A on another anime page', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    const lateEnded = deferred<void>()
    mocks.lastPlayer!.currentTime = 1400
    mocks.reportProgress.mockImplementationOnce(() => lateEnded.promise)
    mocks.lastPlayer!.emit('video:ended')
    await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 1400, true))

    await switchRoute('9', '2')
    lateEnded.resolve()
    await flushPromises()
    expect(progressMap(wrapper).has(3)).toBe(false)
    expect(wrapper.find('.watch-state').text()).toBe('未看')
    expect(wrapper.find('.watch-meta').text()).toContain('已观看 0/2')
    wrapper.unmount()
  })

  function setPlayback(currentTime: number, duration: number) {
    const player = mocks.lastPlayer as unknown as { currentTime: number; duration: number }
    player.currentTime = currentTime
    player.duration = duration
  }

  it('serializes the final save on destroy behind a pending earlier save of the same episode', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    const first = deferred<void>()
    setPlayback(30, 1000)
    mocks.reportProgress.mockImplementationOnce(() => first.promise)
    mocks.lastPlayer!.emit('video:pause')
    await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 30, false))

    // 销毁时的最终保存（75 秒）不得越过尚未完成的 30 秒保存
    setPlayback(75, 1000)
    await switchRoute('7')
    expect(mocks.reportProgress.mock.calls.map((call) => call.slice(0, 2))).toEqual([[3, 30]])

    first.resolve()
    await flushPromises()
    expect(mocks.reportProgress.mock.calls.map((call) => call.slice(0, 2))).toEqual([
      [3, 30],
      [3, 75],
    ])
    wrapper.unmount()
  })

  it('still sends the final save on destroy after a failed earlier save', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    const first = deferred<void>()
    setPlayback(30, 1000)
    mocks.reportProgress.mockImplementationOnce(() => first.promise)
    mocks.lastPlayer!.emit('video:pause')
    await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 30, false))
    setPlayback(75, 1000)
    await switchRoute('7')
    first.reject(new ApiError(5000, 'save failed'))
    await flushPromises()
    expect(mocks.reportProgress).toHaveBeenLastCalledWith(3, 75, false)
    expect(wrapper.find('.progress-error').exists()).toBe(false)
    wrapper.unmount()
  })

  it('marks the previous episode watched in the list when the destroy save at 95% succeeds', async () => {
    mocks.getAnimeProgress.mockResolvedValue([progressRow(3, 50, false)])
    const wrapper = mountWatch()
    await flushPromises()
    expect(episodeRowState(wrapper, 0)).toBe('进行中')
    setPlayback(950, 1000)
    await switchRoute('7')
    expect(mocks.reportProgress).toHaveBeenCalledWith(3, 950, true)
    expect(episodeRowState(wrapper, 0)).toBe('已看')
    expect(wrapper.find('.watch-meta').text()).toContain('已观看 1/2')
    expect(wrapper.find('.watch-state').text()).toBe('未看')
    expect(episodeRowState(wrapper, 1)).toBe('未看')
    expect(wrapper.find('.progress-error').exists()).toBe(false)
    wrapper.unmount()
  })

  it('does not show a failed destroy save on the new page nor write its position', async () => {
    mocks.getAnimeProgress.mockResolvedValue([progressRow(3, 50, false)])
    const wrapper = mountWatch()
    await flushPromises()
    setPlayback(950, 1000)
    mocks.reportProgress.mockRejectedValueOnce(new ApiError(5000, 'save failed'))
    await switchRoute('7')
    expect(wrapper.find('.progress-error').exists()).toBe(false)
    expect(episodeRowState(wrapper, 0)).toBe('进行中')
    wrapper.unmount()
  })

  it('discards a late watched destroy save of anime A on another anime page', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    const late = deferred<void>()
    setPlayback(950, 1000)
    mocks.reportProgress.mockImplementationOnce(() => late.promise)
    await switchRoute('9', '2')
    late.resolve()
    await flushPromises()
    expect(progressMap(wrapper).has(3)).toBe(false)
    expect(wrapper.find('.watch-meta').text()).toContain('已观看 0/2')
    wrapper.unmount()
  })

  describe('session binding of queued saves', () => {
    // 记录每次真正发出请求时拦截器会读到的登录凭据（与 api/index.ts 的 request 拦截器同源）。
    function recordTokens() {
      const sent: Array<{ args: unknown[]; token: string | null }> = []
      return {
        sent,
        impl: (...args: unknown[]) => {
          sent.push({ args, token: localStorage.getItem(TOKEN_STORAGE_KEY) })
          return Promise.resolve()
        },
      }
    }

    it('drops the queued final save on destroy when the session changed while it waited', async () => {
      localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
      const wrapper = mountWatch()
      await flushPromises()
      const first = deferred<void>()
      const recorder = recordTokens()
      setPlayback(30, 1000)
      mocks.reportProgress.mockImplementationOnce((...args: unknown[]) => {
        recorder.sent.push({ args, token: localStorage.getItem(TOKEN_STORAGE_KEY) })
        return first.promise
      })
      mocks.lastPlayer!.emit('video:pause')
      await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 30, false, 'token-A'))

      setPlayback(950, 1000)
      mocks.reportProgress.mockImplementation(recorder.impl)
      await switchRoute('7') // 销毁时的最终保存入队（凭据 A），仍在等 30 秒那条
      localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
      first.resolve()
      await flushPromises()

      // 不得用账号 B 的凭据发出旧账号的断点/已看
      expect(recorder.sent.map((item) => item.token)).toEqual(['token-A'])
      expect(mocks.reportProgress).toHaveBeenCalledTimes(1)
      expect(episodeRowState(wrapper, 0)).toBe('未看')
      expect(progressMap(wrapper).has(3)).toBe(false)
      expect(wrapper.find('.progress-error').exists()).toBe(false)
      wrapper.unmount()
    })

    it('drops a queued periodic save when the session changed while it waited', async () => {
      localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
      const wrapper = mountWatch()
      await flushPromises()
      const first = deferred<void>()
      mocks.reportProgress.mockImplementationOnce(() => first.promise)
      setPlayback(30, 1000)
      mocks.lastPlayer!.emit('video:pause')
      await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 30, false, 'token-A'))

      setPlayback(50, 1000)
      mocks.lastPlayer!.emit('video:pause') // 排在队列里，凭据 A
      localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
      first.resolve()
      await flushPromises()
      expect(mocks.reportProgress).toHaveBeenCalledTimes(1)
      // 排队的 50 秒被丢弃；已发出的 30 秒其响应返回时会话已变，同样不写 UI
      expect(progressMap(wrapper).get(3)).toBeUndefined()
      wrapper.unmount()
    })

    it('drops a queued save after logout clears the credential, without UI writes', async () => {
      localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
      const wrapper = mountWatch()
      await flushPromises()
      const first = deferred<void>()
      mocks.reportProgress.mockImplementationOnce(() => first.promise)
      setPlayback(30, 1000)
      mocks.lastPlayer!.emit('video:pause')
      await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 30, false, 'token-A'))
      setPlayback(50, 1000)
      mocks.lastPlayer!.emit('video:pause')
      localStorage.removeItem(TOKEN_STORAGE_KEY)
      first.reject(new ApiError(5000, 'save failed'))
      await flushPromises()
      expect(mocks.reportProgress).toHaveBeenCalledTimes(1)
      wrapper.unmount()
    })

    it('still sends queued saves when the session is unchanged', async () => {
      localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
      const wrapper = mountWatch()
      await flushPromises()
      const first = deferred<void>()
      mocks.reportProgress.mockImplementationOnce(() => first.promise)
      setPlayback(30, 1000)
      mocks.lastPlayer!.emit('video:pause')
      await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 30, false, 'token-A'))
      setPlayback(950, 1000)
      await switchRoute('7')
      first.resolve()
      await flushPromises()
      expect(mocks.reportProgress.mock.calls.map((call) => call.slice(0, 3))).toEqual([
        [3, 30, false],
        [3, 950, true],
      ])
      expect(episodeRowState(wrapper, 0)).toBe('已看')
      wrapper.unmount()
    })
  })

  describe('progress writes bound to the session of the page load', () => {
    function loginAs(token: string) {
      localStorage.setItem(TOKEN_STORAGE_KEY, token)
    }

    async function mountAs(token: string) {
      loginAs(token)
      const wrapper = mountWatch()
      await flushPromises()
      return wrapper
    }

    it('manual mark after another tab logged in as B sends nothing and shows nothing', async () => {
      const wrapper = await mountAs('token-A')
      loginAs('token-B')
      await markButton(wrapper).trigger('click')
      await flushPromises()
      expect(mocks.reportProgress).not.toHaveBeenCalled()
      expect(wrapper.find('[data-testid="mark-episode-watched-error"]').exists()).toBe(false)
      expect(markButton(wrapper).text()).toBe('标为已看完')
      expect(progressMap(wrapper).has(3)).toBe(false)
      wrapper.unmount()
    })

    it('manual mark success arriving after the session changed does not write UI', async () => {
      const wrapper = await mountAs('token-A')
      const ack = deferred<void>()
      mocks.reportProgress.mockImplementationOnce(() => ack.promise)
      await markButton(wrapper).trigger('click')
      expect(mocks.reportProgress).toHaveBeenCalledTimes(1)
      loginAs('token-B')
      ack.resolve()
      await flushPromises()
      expect(progressMap(wrapper).has(3)).toBe(false)
      expect(wrapper.find('.watch-state').text()).toBe('未看')
      expect(wrapper.find('.watch-meta').text()).toContain('已观看 0/2')
      expect(markButton(wrapper).text()).toBe('标为已看完')
      wrapper.unmount()
    })

    it('manual mark failure arriving after the session changed shows no error', async () => {
      const wrapper = await mountAs('token-A')
      const ack = deferred<void>()
      mocks.reportProgress.mockImplementationOnce(() => ack.promise)
      await markButton(wrapper).trigger('click')
      loginAs('token-B')
      ack.reject(new ApiError(5000, 'boom'))
      await flushPromises()
      expect(wrapper.find('[data-testid="mark-episode-watched-error"]').exists()).toBe(false)
      expect(markButton(wrapper).text()).toBe('标为已看完')
      wrapper.unmount()
    })

    it('the final save on episode switch is not sent with B credentials', async () => {
      const wrapper = await mountAs('token-A')
      setPlayback(75, 1000)
      loginAs('token-B')
      await switchRoute('7')
      expect(mocks.reportProgress).not.toHaveBeenCalled()
      expect(progressMap(wrapper).has(3)).toBe(false)
      wrapper.unmount()
    })

    it('the final save on unmount is not sent with B credentials', async () => {
      const wrapper = await mountAs('token-A')
      setPlayback(75, 1000)
      loginAs('token-B')
      wrapper.unmount()
      await flushPromises()
      expect(mocks.reportProgress).not.toHaveBeenCalled()
    })

    it('periodic/pause and ended reports are not sent after the session changed', async () => {
      const wrapper = await mountAs('token-A')
      loginAs('token-B')
      setPlayback(30, 1000)
      mocks.lastPlayer!.emit('video:pause')
      mocks.lastPlayer!.emit('video:ended')
      await flushPromises()
      expect(mocks.reportProgress).not.toHaveBeenCalled()
      expect(progressMap(wrapper).has(3)).toBe(false)
      expect(wrapper.find('.progress-error').exists()).toBe(false)
      wrapper.unmount()
    })

    it('auto save responses arriving after the session changed write no UI (success and failure)', async () => {
      const wrapper = await mountAs('token-A')
      const ok = deferred<void>()
      mocks.reportProgress.mockImplementationOnce(() => ok.promise)
      setPlayback(950, 1000)
      mocks.lastPlayer!.emit('video:pause')
      await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledWith(3, 950, true, 'token-A'))
      loginAs('token-B')
      ok.resolve()
      await flushPromises()
      expect(progressMap(wrapper).has(3)).toBe(false)
      expect(episodeRowState(wrapper, 0)).toBe('未看')
      wrapper.unmount()

      loginAs('token-A')
      const second = mountWatch()
      await flushPromises()
      const bad = deferred<void>()
      mocks.reportProgress.mockImplementationOnce(() => bad.promise)
      setPlayback(30, 1000)
      mocks.lastPlayer!.emit('video:pause')
      await vi.waitFor(() => expect(mocks.reportProgress).toHaveBeenCalledTimes(2))
      loginAs('token-B')
      bad.reject(new ApiError(5000, 'save failed'))
      await flushPromises()
      expect(second.find('.progress-error').exists()).toBe(false)
      second.unmount()
    })

    async function markAsAThenAsB() {
      const wrapper = await mountAs('token-A')
      const ackA = deferred<void>()
      mocks.reportProgress.mockImplementationOnce(() => ackA.promise)
      await markButton(wrapper).trigger('click')
      expect(mocks.reportProgress).toHaveBeenCalledTimes(1)

      loginAs('token-B')
      await switchRoute('7')
      await switchRoute('3')
      const ackB = deferred<void>()
      mocks.reportProgress.mockImplementationOnce(() => ackB.promise)
      await markButton(wrapper).trigger('click')
      expect(mocks.reportProgress).toHaveBeenCalledTimes(2)
      expect(markButton(wrapper).text()).toBe('标记中…')
      return { wrapper, ackA, ackB }
    }

    it("A's late success does not release B's in-flight mark of the same episode", async () => {
      const { wrapper, ackA, ackB } = await markAsAThenAsB()
      ackA.resolve()
      await flushPromises()
      expect(markButton(wrapper).text()).toBe('标记中…')
      expect(markButton(wrapper).attributes('disabled')).toBeDefined()
      await markButton(wrapper).trigger('click')
      expect(mocks.reportProgress).toHaveBeenCalledTimes(2)
      expect(wrapper.find('.watch-state').text()).toBe('未看')

      ackB.resolve()
      await flushPromises()
      expect(markButton(wrapper).text()).toBe('已看完')
      wrapper.unmount()
    })

    it("A's late failure does not release B's in-flight mark of the same episode", async () => {
      const { wrapper, ackA, ackB } = await markAsAThenAsB()
      ackA.reject(new ApiError(5000, 'boom'))
      await flushPromises()
      expect(markButton(wrapper).text()).toBe('标记中…')
      await markButton(wrapper).trigger('click')
      expect(mocks.reportProgress).toHaveBeenCalledTimes(2)
      expect(wrapper.find('[data-testid="mark-episode-watched-error"]').exists()).toBe(false)

      ackB.resolve()
      await flushPromises()
      expect(markButton(wrapper).text()).toBe('已看完')
      wrapper.unmount()
    })

    it('passes the bound session token explicitly for manual, periodic/ended and destroy saves', async () => {
      const wrapper = await mountAs('token-A')
      await markButton(wrapper).trigger('click')
      await flushPromises()
      expect(mocks.reportProgress).toHaveBeenLastCalledWith(3, 0, true, 'token-A')

      setPlayback(30, 1000)
      mocks.lastPlayer!.emit('video:pause')
      await flushPromises()
      expect(mocks.reportProgress).toHaveBeenLastCalledWith(3, 30, false, 'token-A')
      mocks.lastPlayer!.emit('video:ended')
      await flushPromises()
      expect(mocks.reportProgress).toHaveBeenLastCalledWith(3, 30, true, 'token-A')

      setPlayback(75, 1000)
      await switchRoute('7')
      expect(mocks.reportProgress).toHaveBeenLastCalledWith(3, 75, false, 'token-A')
      wrapper.unmount()
    })

    it('passes the token of the session of the latest load after a reload', async () => {
      const wrapper = await mountAs('token-A')
      loginAs('token-B')
      await switchRoute('7')
      await markButton(wrapper).trigger('click')
      await flushPromises()
      expect(mocks.reportProgress).toHaveBeenLastCalledWith(7, 0, true, 'token-B')
      wrapper.unmount()
    })

    it('reloading after the session changed rebinds to B and drops A confirmations', async () => {
      const wrapper = await mountAs('token-A')
      await markButton(wrapper).trigger('click')
      await flushPromises()
      expect(wrapper.find('.watch-state').text()).toBe('已看')

      loginAs('token-B')
      mocks.getAnimeProgress.mockResolvedValue([])
      await switchRoute('7')
      await switchRoute('3')
      // A 的已确认不带入 B 的页面
      expect(wrapper.find('.watch-state').text()).toBe('未看')
      mocks.reportProgress.mockClear()
      await markButton(wrapper).trigger('click')
      await flushPromises()
      expect(mocks.reportProgress).toHaveBeenCalledWith(3, 0, true, 'token-B')
      expect(wrapper.find('.watch-state').text()).toBe('已看')
      wrapper.unmount()
    })
  })

  it('stops UI writes after unmount and swallows late results', async () => {
    const ack = deferred<void>()
    mocks.reportProgress.mockImplementationOnce(() => ack.promise)
    const wrapper = mountWatch()
    await flushPromises()
    await markButton(wrapper).trigger('click')
    const map = progressMap(wrapper)
    wrapper.unmount()
    ack.resolve()
    await flushPromises()
    expect(map.size).toBe(0)

    const failing = deferred<void>()
    mocks.reportProgress.mockImplementationOnce(() => failing.promise)
    const second = mountWatch()
    await flushPromises()
    await markButton(second).trigger('click')
    second.unmount()
    failing.reject(new Error('late'))
    await flushPromises()
    expect(mocks.reportProgress).toHaveBeenCalledTimes(2)
  })

  it('allows manual marking while paused with no playback progress', async () => {
    const wrapper = mountWatch()
    await flushPromises()
    mocks.lastPlayer!.emit('video:pause')
    await flushPromises()
    mocks.reportProgress.mockClear()
    await markButton(wrapper).trigger('click')
    await flushPromises()
    expect(mocks.reportProgress).toHaveBeenCalledTimes(1)
    expect(mocks.reportProgress).toHaveBeenCalledWith(3, 0, true)
    wrapper.unmount()
  })
})
