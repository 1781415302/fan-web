import { flushPromises, mount } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import AnimeDetailView from './AnimeDetailView.vue'
import api, { ApiError, TOKEN_STORAGE_KEY } from '../api'
import {
  deleteMissing,
  getAnime,
  listEpisodes,
  previewMissing,
  scanAnime,
  type MissingPreview,
} from '../api/anime'
import { getAnimeProgress } from '../api/progress'
import { useAuthStore } from '../stores/auth'

const routeHolder = vi.hoisted(() => ({ route: null as { params: { id: string } } | null }))

vi.mock('vue-router', async () => {
  const { reactive } = await import('vue')
  routeHolder.route = reactive({ params: { id: '1' } })
  return {
    useRoute: () => routeHolder.route,
    useRouter: () => ({ push: vi.fn() }),
  }
})

vi.mock('../api/anime', () => ({
  getAnime: vi.fn(),
  listEpisodes: vi.fn(),
  scanAnime: vi.fn(),
  updateAnime: vi.fn(),
  deleteAnime: vi.fn(),
  previewMissing: vi.fn(),
  deleteMissing: vi.fn(),
}))
vi.mock('../api/progress', () => ({
  getAnimeProgress: vi.fn(),
}))

function mountDetail(isAdmin: boolean) {
  const pinia = createPinia()
  setActivePinia(pinia)
  const store = useAuthStore()
  store.setSession('tok', { id: 1, username: 'u', is_admin: isAdmin, created_at: '' })
  return mount(AnimeDetailView, { global: { plugins: [pinia] } })
}

describe('AnimeDetailView admin controls', () => {
  beforeEach(async () => {
    window.localStorage.clear()
    vi.clearAllMocks()
    const { getAnime, listEpisodes } = await import('../api/anime')
    const { getAnimeProgress } = await import('../api/progress')
    ;(getAnime as unknown as ReturnType<typeof vi.fn>).mockResolvedValue({
      id: 1,
      title: 'Test Anime',
      title_cn: '',
      bangumi_id: 1,
      cover: '',
      summary: 'summary',
      ep_count: 1,
      file_path: 'dir',
      created_at: '',
    })
    ;(listEpisodes as unknown as ReturnType<typeof vi.fn>).mockResolvedValue([])
    ;(getAnimeProgress as unknown as ReturnType<typeof vi.fn>).mockResolvedValue([])
  })

  it('hides edit/scan/delete for ordinary users', async () => {
    const wrapper = mountDetail(false)
    await flushPromises()
    expect(wrapper.text()).not.toContain('编辑信息')
    expect(wrapper.text()).not.toContain('删除番剧')
    wrapper.unmount()
  })

  it('shows edit/scan/delete for admins', async () => {
    const wrapper = mountDetail(true)
    await flushPromises()
    expect(wrapper.text()).toContain('编辑信息')
    expect(wrapper.text()).toContain('删除番剧')
    wrapper.unmount()
  })
})
type Deferred<T> = { promise: Promise<T>; resolve: (value: T) => void; reject: (error: unknown) => void }

function deferred<T>(): Deferred<T> {
  let resolve!: (value: T) => void
  let reject!: (error: unknown) => void
  const promise = new Promise<T>((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

function asMock(fn: unknown) {
  return fn as ReturnType<typeof vi.fn>
}

// 契约 4.1 例：库有第 3、4 集，磁盘只有第 4 集；预览只列第 3 集的行 ID 与计数。
const ep3 = { id: 30, anime_id: 1, ep_number: 3, title: '', file_path: 'ep03.mkv', duration: 1440 }
const ep4 = { id: 40, anime_id: 1, ep_number: 4, title: '', file_path: 'ep04.mkv', duration: 1440 }
const ep3Preview: MissingPreview = {
  anime_id: 1,
  revision: 'rev-a',
  items: [{ episode_id: 30, ep_number: 3, file_name: 'ep03.mkv', progress_count: 1, pending_count: 1 }],
}

function findButton(wrapper: ReturnType<typeof mount>, text: string) {
  return wrapper.findAll('button').find((button) => button.text().includes(text))
}

async function openPreview(wrapper: ReturnType<typeof mount>) {
  await findButton(wrapper, '清理失效剧集')!.trigger('click')
  await flushPromises()
}

describe('FWE missing episode cleanup', () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.clearAllMocks()
    routeHolder.route!.params.id = '1'
    asMock(getAnime).mockImplementation(async (id: number) => ({
      id,
      title: `Anime ${id}`,
      title_cn: '',
      bangumi_id: 1,
      cover: '',
      summary: 'summary',
      ep_count: 4,
      file_path: 'dir',
      created_at: '',
    }))
    asMock(listEpisodes).mockResolvedValue([ep3, ep4])
    asMock(getAnimeProgress).mockResolvedValue([
      { episode_id: 30, position: 123, watched: true, updated_at: '' },
    ])
    asMock(previewMissing).mockResolvedValue(ep3Preview)
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  it('api calls the admin C1 endpoints and unwraps business errors', async () => {
    const actual = await vi.importActual<typeof import('../api/anime')>('../api/anime')
    const getSpy = vi.spyOn(api, 'get').mockResolvedValue({ data: { code: 0, message: 'ok', data: ep3Preview } })
    await expect(actual.previewMissing(1)).resolves.toEqual(ep3Preview)
    expect(getSpy).toHaveBeenCalledWith('/admin/animes/1/missing')

    const postSpy = vi.spyOn(api, 'post').mockResolvedValue({ data: { code: 0, message: 'ok', data: { deleted: 1 } } })
    await expect(actual.deleteMissing(1, 'rev-a', [30])).resolves.toEqual({ deleted: 1 })
    expect(postSpy).toHaveBeenCalledWith('/admin/animes/1/missing/cleanup', { revision: 'rev-a', episode_ids: [30] })

    postSpy.mockResolvedValue({
      data: { code: 9999, message: '剧集已变化', data: { reason: 'conflict', message: '剧集已变化' } },
    })
    await expect(actual.deleteMissing(1, 'rev-a', [30])).rejects.toMatchObject({ code: 9999, message: '剧集已变化' })
  })

  it('ordinary users cannot see or call cleanup', async () => {
    const wrapper = mountDetail(false)
    await flushPromises()
    expect(findButton(wrapper, '清理失效剧集')).toBeUndefined()
    expect(previewMissing).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('previews only missing rows with counts and the disk-untouched notice', async () => {
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    expect(previewMissing).toHaveBeenCalledWith(1)
    const rows = wrapper.findAll('.cleanup-table tbody tr')
    expect(rows).toHaveLength(1)
    expect(rows[0].text()).toContain('第 3 话')
    expect(rows[0].text()).toContain('ep03.mkv')
    expect(rows[0].text()).toContain('1 条')
    expect(wrapper.find('.cleanup-table').text()).not.toContain('ep04.mkv')
    expect(wrapper.text()).toContain('磁盘文件不受影响')
    expect(findButton(wrapper, '确认清理 1 集')).toBeDefined()
    expect(deleteMissing).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('empty preview disables confirmation', async () => {
    asMock(previewMissing).mockResolvedValue({ anime_id: 1, revision: 'rev-empty', items: [] })
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    expect(wrapper.text()).toContain('没有失效剧集')
    expect(findButton(wrapper, '确认清理')).toBeUndefined()
    expect(deleteMissing).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('cancelling the second confirmation sends nothing and keeps the preview', async () => {
    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(false)
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(confirmSpy).toHaveBeenCalledTimes(1)
    expect(deleteMissing).not.toHaveBeenCalled()
    expect(wrapper.findAll('.cleanup-table tbody tr')).toHaveLength(1)
    wrapper.unmount()
  })

  it('confirmed cleanup sends revision with all preview ids and reloads detail, episodes and progress', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    asMock(deleteMissing).mockResolvedValue({ deleted: 1 })
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    asMock(listEpisodes).mockResolvedValue([ep4])
    asMock(getAnimeProgress).mockResolvedValue([])
    const getAnimeCalls = asMock(getAnime).mock.calls.length
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(deleteMissing).toHaveBeenCalledTimes(1)
    expect(deleteMissing).toHaveBeenCalledWith(1, 'rev-a', [30])
    expect(asMock(getAnime).mock.calls.length).toBe(getAnimeCalls + 1)
    expect(listEpisodes).toHaveBeenCalledTimes(2)
    expect(getAnimeProgress).toHaveBeenCalledTimes(2)
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    expect(wrapper.text()).toContain('已清理 1 集失效剧集')
    expect(wrapper.findAll('.episode-tile')).toHaveLength(1)
    expect(wrapper.text()).toContain('1 集已入库')
    wrapper.unmount()
  })

  it('conflict shows the message, deletes nothing locally and requires a new preview', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    asMock(deleteMissing).mockRejectedValue(new ApiError(9999, '剧集已变化，请重新预览后再清理'))
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('剧集已变化，请重新预览后再清理')
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    expect(findButton(wrapper, '确认清理')).toBeUndefined()
    expect(listEpisodes).toHaveBeenCalledTimes(1)
    expect(wrapper.findAll('.episode-tile')).toHaveLength(2)
    // 重新预览会再次请求服务端，而不是复用旧快照。
    asMock(previewMissing).mockResolvedValue({ ...ep3Preview, revision: 'rev-b' })
    await openPreview(wrapper)
    expect(previewMissing).toHaveBeenCalledTimes(2)
    asMock(deleteMissing).mockResolvedValue({ deleted: 1 })
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(deleteMissing).toHaveBeenLastCalledWith(1, 'rev-b', [30])
    wrapper.unmount()
  })

  it('preview failure shows the message and leaves no preview', async () => {
    asMock(previewMissing).mockRejectedValue(new ApiError(9999, '目录不可读，无法确认失效剧集'))
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    expect(wrapper.text()).toContain('目录不可读，无法确认失效剧集')
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    wrapper.unmount()
  })

  it('blocks re-entry while preview or cleanup is in flight', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const pendingPreview = deferred<MissingPreview>()
    asMock(previewMissing).mockReturnValue(pendingPreview.promise)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '清理失效剧集')!.trigger('click')
    const checking = findButton(wrapper, '检查中')!
    expect(checking.attributes('disabled')).toBeDefined()
    await checking.trigger('click')
    expect(previewMissing).toHaveBeenCalledTimes(1)
    pendingPreview.resolve(ep3Preview)
    await flushPromises()

    const pendingDelete = deferred<{ deleted: number }>()
    asMock(deleteMissing).mockReturnValue(pendingDelete.promise)
    await findButton(wrapper, '确认清理')!.trigger('click')
    const deleting = findButton(wrapper, '清理中')!
    expect(deleting.attributes('disabled')).toBeDefined()
    await deleting.trigger('click')
    expect(deleteMissing).toHaveBeenCalledTimes(1)
    expect(findButton(wrapper, '清理失效剧集')!.attributes('disabled')).toBeDefined()
    expect(findButton(wrapper, '扫描文件')!.attributes('disabled')).toBeDefined()
    pendingDelete.resolve({ deleted: 1 })
    await flushPromises()
    expect(deleteMissing).toHaveBeenCalledTimes(1)
    wrapper.unmount()
  })

  it('rescan invalidates the preview and drops a late preview response', async () => {
    asMock(scanAnime).mockResolvedValue({ scanned: 2, episodes: [ep3, ep4] })
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    expect(wrapper.find('.cleanup-panel').exists()).toBe(true)
    await findButton(wrapper, '扫描文件')!.trigger('click')
    await flushPromises()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)

    const latePreview = deferred<MissingPreview>()
    asMock(previewMissing).mockReturnValue(latePreview.promise)
    await findButton(wrapper, '清理失效剧集')!.trigger('click')
    await findButton(wrapper, '扫描文件')!.trigger('click')
    latePreview.resolve(ep3Preview)
    await flushPromises()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    expect(findButton(wrapper, '确认清理')).toBeUndefined()
    wrapper.unmount()
  })

  it('switching anime invalidates the preview and ignores late responses for the old anime', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    routeHolder.route!.params.id = '2'
    await flushPromises()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)

    const latePreview = deferred<MissingPreview>()
    asMock(previewMissing).mockReturnValue(latePreview.promise)
    await findButton(wrapper, '清理失效剧集')!.trigger('click')
    expect(previewMissing).toHaveBeenLastCalledWith(2)
    routeHolder.route!.params.id = '1'
    latePreview.resolve({ ...ep3Preview, anime_id: 2 })
    await flushPromises()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    expect(findButton(wrapper, '确认清理')).toBeUndefined()
    expect(deleteMissing).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('session change invalidates the preview and a late cleanup result is not applied', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    const store = useAuthStore()
    store.setSession('tok-2', { id: 2, username: 'v', is_admin: true, created_at: '' })
    await flushPromises()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)

    await openPreview(wrapper)
    const pendingDelete = deferred<{ deleted: number }>()
    asMock(deleteMissing).mockReturnValue(pendingDelete.promise)
    await findButton(wrapper, '确认清理')!.trigger('click')
    const listCalls = asMock(listEpisodes).mock.calls.length
    store.setSession('tok-3', { id: 3, username: 'w', is_admin: true, created_at: '' })
    await flushPromises()
    pendingDelete.resolve({ deleted: 1 })
    await flushPromises()
    expect(wrapper.text()).not.toContain('已清理')
    expect(asMock(listEpisodes).mock.calls.length).toBe(listCalls)
    expect(findButton(wrapper, '清理失效剧集')!.attributes('disabled')).toBeUndefined()
    wrapper.unmount()
  })
})

describe('R22-6 cross-tab session change invalidates the missing-episode cleanup preview', () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.clearAllMocks()
    routeHolder.route!.params.id = '1'
    asMock(getAnime).mockImplementation(async (id: number) => ({
      id,
      title: `Anime ${id}`,
      title_cn: '',
      bangumi_id: 1,
      cover: '',
      summary: 'summary',
      ep_count: 4,
      file_path: 'dir',
      created_at: '',
    }))
    asMock(listEpisodes).mockResolvedValue([ep3, ep4])
    asMock(getAnimeProgress).mockResolvedValue([])
    asMock(previewMissing).mockResolvedValue(ep3Preview)
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  // 模拟另一标签页换号：直接改 localStorage（本页 Pinia 不变），可选地派发 storage 事件。
  function otherTabSwitch(token: string | null, dispatch: boolean) {
    const oldValue = window.localStorage.getItem(TOKEN_STORAGE_KEY)
    if (token === null) window.localStorage.removeItem(TOKEN_STORAGE_KEY)
    else window.localStorage.setItem(TOKEN_STORAGE_KEY, token)
    if (dispatch) {
      window.dispatchEvent(new StorageEvent('storage', { key: TOKEN_STORAGE_KEY, oldValue, newValue: token }))
    }
  }

  it('R22-6 storage event from another tab drops the preview immediately and asks for a new preview', async () => {
    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(true)
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    expect(findButton(wrapper, '确认清理')).toBeDefined()

    otherTabSwitch('tok-b', true)
    await flushPromises()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    expect(findButton(wrapper, '确认清理')).toBeUndefined()
    expect(wrapper.text()).toContain('请重新预览')
    expect(confirmSpy).not.toHaveBeenCalled()
    expect(deleteMissing).not.toHaveBeenCalled()

    // 重新预览绑定新会话后可以正常清理。
    asMock(deleteMissing).mockResolvedValue({ deleted: 1 })
    await openPreview(wrapper)
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(deleteMissing).toHaveBeenCalledTimes(1)
    expect(wrapper.text()).toContain('已清理 1 集失效剧集')
    wrapper.unmount()
  })

  it('R22-6 unrelated storage events keep the preview', async () => {
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    window.localStorage.setItem('fan_web_theme', 'dark')
    window.dispatchEvent(new StorageEvent('storage', { key: 'fan_web_theme', oldValue: null, newValue: 'dark' }))
    window.dispatchEvent(new StorageEvent('storage', { key: TOKEN_STORAGE_KEY, oldValue: 'tok', newValue: 'tok' }))
    await flushPromises()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(true)
    expect(findButton(wrapper, '确认清理')).toBeDefined()
    wrapper.unmount()
  })

  it('R22-6 localStorage clear() in another tab (key null) drops the preview', async () => {
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    window.localStorage.clear()
    window.dispatchEvent(new StorageEvent('storage', { key: null }))
    await flushPromises()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    wrapper.unmount()
  })

  it('R22-6 silent session change (no event) is caught when opening the confirmation', async () => {
    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(true)
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    otherTabSwitch('tok-b', false)
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(confirmSpy).not.toHaveBeenCalled()
    expect(deleteMissing).not.toHaveBeenCalled()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    expect(wrapper.text()).toContain('请重新预览')
    wrapper.unmount()
  })

  it('R22-6 session change while the confirmation dialog is open is caught right before sending', async () => {
    const confirmSpy = vi.spyOn(window, 'confirm').mockImplementation(() => {
      otherTabSwitch('tok-b', false)
      return true
    })
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(confirmSpy).toHaveBeenCalledTimes(1)
    expect(deleteMissing).not.toHaveBeenCalled()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    expect(wrapper.text()).toContain('请重新预览')
    wrapper.unmount()
  })

  it('R22-6 logout in another tab (token removed) during the dialog also blocks sending', async () => {
    vi.spyOn(window, 'confirm').mockImplementation(() => {
      otherTabSwitch(null, false)
      return true
    })
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(deleteMissing).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('R22-6 silent session change while cleanup is in flight: the response is not applied', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    const pendingDelete = deferred<{ deleted: number }>()
    asMock(deleteMissing).mockReturnValue(pendingDelete.promise)
    await findButton(wrapper, '确认清理')!.trigger('click')
    expect(deleteMissing).toHaveBeenCalledTimes(1)
    const listCalls = asMock(listEpisodes).mock.calls.length
    otherTabSwitch('tok-b', false)
    pendingDelete.resolve({ deleted: 1 })
    await flushPromises()
    expect(wrapper.text()).not.toContain('已清理')
    expect(asMock(listEpisodes).mock.calls.length).toBe(listCalls)
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    expect(wrapper.text()).toContain('请重新预览')
    expect(findButton(wrapper, '清理失效剧集')!.attributes('disabled')).toBeUndefined()
    wrapper.unmount()
  })

  it('R22-6 silent session change while cleanup fails in flight: the old error is not applied', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    const pendingDelete = deferred<{ deleted: number }>()
    asMock(deleteMissing).mockReturnValue(pendingDelete.promise)
    await findButton(wrapper, '确认清理')!.trigger('click')
    otherTabSwitch('tok-b', false)
    pendingDelete.reject(new ApiError(9999, '剧集已变化'))
    await flushPromises()
    expect(wrapper.text()).not.toContain('剧集已变化')
    expect(wrapper.text()).toContain('请重新预览')
    wrapper.unmount()
  })

  it('R22-6 silent session change while the preview is loading: the late preview is dropped', async () => {
    const latePreview = deferred<MissingPreview>()
    asMock(previewMissing).mockReturnValue(latePreview.promise)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '清理失效剧集')!.trigger('click')
    otherTabSwitch('tok-b', false)
    latePreview.resolve(ep3Preview)
    await flushPromises()
    expect(wrapper.find('.cleanup-panel').exists()).toBe(false)
    expect(findButton(wrapper, '确认清理')).toBeUndefined()
    expect(findButton(wrapper, '清理失效剧集')!.attributes('disabled')).toBeUndefined()
    wrapper.unmount()
  })

  it('R22-6 silent session change during the post-cleanup reload: the cleaned count is not shown', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    asMock(deleteMissing).mockResolvedValue({ deleted: 1 })
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    const pendingReload = deferred<typeof ep4[]>()
    asMock(listEpisodes).mockReturnValue(pendingReload.promise)
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(deleteMissing).toHaveBeenCalledTimes(1)
    otherTabSwitch('tok-b', false)
    pendingReload.resolve([ep4])
    await flushPromises()
    expect(wrapper.text()).not.toContain('已清理')
    expect(wrapper.text()).toContain('请重新预览')
    expect(findButton(wrapper, '清理失效剧集')!.attributes('disabled')).toBeUndefined()
    wrapper.unmount()
  })

  it('R22-6 the storage listener is removed on unmount', async () => {
    const removeSpy = vi.spyOn(window, 'removeEventListener')
    const wrapper = mountDetail(true)
    await flushPromises()
    wrapper.unmount()
    expect(removeSpy.mock.calls.some(([type]) => type === 'storage')).toBe(true)
  })
})

