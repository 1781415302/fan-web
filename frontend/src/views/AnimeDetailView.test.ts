import { flushPromises, mount } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import AnimeDetailView from './AnimeDetailView.vue'
import api, { ApiError, TOKEN_STORAGE_KEY } from '../api'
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
import { useAuthStore } from '../stores/auth'

const routeHolder = vi.hoisted(() => ({
  route: null as { params: { id: string } } | null,
  router: null as { push: ReturnType<typeof vi.fn>; replace: ReturnType<typeof vi.fn> } | null,
}))

vi.mock('vue-router', async () => {
  const { reactive } = await import('vue')
  routeHolder.route = reactive({ params: { id: '1' } })
  routeHolder.router = { push: vi.fn(), replace: vi.fn() }
  return {
    useRoute: () => routeHolder.route,
    useRouter: () => routeHolder.router,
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
  rebindAnime: vi.fn(),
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

// 挂起的保存请求统一登记：afterEach 中全部 resolve 并冲刷，即使用例中途失败，
// 模块级的同番剧写锁也会随请求结束而释放，不会泄漏到后续用例。
const pendingSaveDeferreds: Deferred<void>[] = []

function saveDeferred() {
  const pending = deferred<void>()
  pendingSaveDeferreds.push(pending)
  return pending
}

async function drainPendingSaves() {
  for (const pending of pendingSaveDeferreds.splice(0)) pending.resolve()
  await flushPromises()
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
    expect(previewMissing).toHaveBeenCalledWith(1, 'tok')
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
    expect(deleteMissing).toHaveBeenCalledWith(1, 'rev-a', [30], 'tok')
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
    expect(deleteMissing).toHaveBeenLastCalledWith(1, 'rev-b', [30], 'tok')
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
    expect(previewMissing).toHaveBeenLastCalledWith(2, 'tok')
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


describe('R22B-P1_2 detail load requests are sequenced and bound to the route anime id', () => {
  function animeOf(id: number) {
    return {
      id,
      title: `Anime ${id}`,
      title_cn: '',
      bangumi_id: 9500 + id,
      cover: '',
      summary: 'summary',
      ep_count: 4,
      file_path: `dir${id}`,
      created_at: '',
    }
  }

  beforeEach(() => {
    window.localStorage.clear()
    vi.clearAllMocks()
    routeHolder.route!.params.id = '1'
    asMock(getAnime).mockImplementation(async (id: number) => animeOf(id))
    asMock(listEpisodes).mockResolvedValue([ep3, ep4])
    asMock(getAnimeProgress).mockResolvedValue([])
    asMock(previewMissing).mockResolvedValue(ep3Preview)
    asMock(deleteAnime).mockResolvedValue(undefined)
    asMock(updateAnime).mockResolvedValue(undefined)
    asMock(rebindAnime).mockImplementation(async (id: number, bangumiId: number) => ({ ...animeOf(id), bangumi_id: bangumiId }))
    asMock(scanAnime).mockResolvedValue({ scanned: 2, episodes: [ep3, ep4] })
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  function title(wrapper: ReturnType<typeof mount>) {
    return wrapper.find('#detail-title').exists() ? wrapper.find('#detail-title').text() : ''
  }

  it('R22B-P1_2 reviewer repro: late post-cleanup reload of A after switching to B does not overwrite B, delete targets the shown anime', async () => {
    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(true)
    asMock(deleteMissing).mockResolvedValue({ deleted: 1 })
    const wrapper = mountDetail(true)
    await flushPromises()
    await openPreview(wrapper)
    const lateA = deferred<ReturnType<typeof animeOf>>()
    asMock(getAnime).mockImplementation((id: number) => (id === 1 ? lateA.promise : Promise.resolve(animeOf(id))))
    await findButton(wrapper, '确认清理')!.trigger('click')
    await flushPromises()
    expect(deleteMissing).toHaveBeenCalledWith(1, 'rev-a', [30], 'tok')

    routeHolder.route!.params.id = '2'
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 2')

    lateA.resolve(animeOf(1))
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 2')
    expect(wrapper.text()).not.toContain('Anime 1')
    expect(wrapper.text()).toContain('dir2')

    await findButton(wrapper, '删除番剧')!.trigger('click')
    await flushPromises()
    expect(confirmSpy).toHaveBeenCalled()
    expect(deleteAnime).toHaveBeenCalledTimes(1)
    expect(deleteAnime).toHaveBeenCalledWith(2)
    wrapper.unmount()
  })

  it('R22B-P1_2 a late failure of the old anime load does not overwrite the new anime or set its error', async () => {
    const lateA = deferred<ReturnType<typeof animeOf>>()
    asMock(getAnime).mockImplementation((id: number) => (id === 1 ? lateA.promise : Promise.resolve(animeOf(id))))
    const wrapper = mountDetail(true)
    await flushPromises()
    routeHolder.route!.params.id = '2'
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 2')
    lateA.reject(new ApiError(9999, '番剧 1 加载失败'))
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 2')
    expect(wrapper.text()).not.toContain('番剧 1 加载失败')
    expect(wrapper.text()).not.toContain('番剧不存在')
    expect(wrapper.findAll('.episode-tile')).toHaveLength(2)
    wrapper.unmount()
  })

  it('R22B-P1_2 the old load finally does not clear the loading state of the newer load', async () => {
    const lateA = deferred<ReturnType<typeof animeOf>>()
    const pendingB = deferred<ReturnType<typeof animeOf>>()
    const wrapper = mountDetail(true)
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 1')
    // A 的再次加载（如编辑后刷新）在途时切到 B，B 也在途。
    asMock(getAnime).mockImplementation((id: number) => (id === 1 ? lateA.promise : pendingB.promise))
    asMock(updateAnime).mockResolvedValue(undefined)
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledWith(1, expect.objectContaining({ title: 'Anime 1' }))
    routeHolder.route!.params.id = '2'
    await flushPromises()
    lateA.resolve(animeOf(1))
    await flushPromises()
    expect(wrapper.text()).toContain('加载中')
    expect(findButton(wrapper, '删除番剧')).toBeUndefined()
    pendingB.resolve(animeOf(2))
    await flushPromises()
    expect(wrapper.text()).not.toContain('加载中')
    expect(title(wrapper)).toBe('Anime 2')
    wrapper.unmount()
  })

  it('R22B-P1_2 an edit form opened for A is not submitted against B after switching', async () => {
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    expect((wrapper.find('#edit-title').element as HTMLInputElement).value).toBe('Anime 1')
    routeHolder.route!.params.id = '2'
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 2')
    if (wrapper.find('form.edit-form').exists()) {
      await wrapper.find('form.edit-form').trigger('submit')
      await flushPromises()
    }
    expect(updateAnime).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('R22B-P1_2 a late rebind response for A does not overwrite B', async () => {
    const pendingRebind = deferred<ReturnType<typeof animeOf>>()
    asMock(rebindAnime).mockReturnValue(pendingRebind.promise)
    const wrapper = mountDetail(true)
    await flushPromises()
    await wrapper.find('#rebind-bangumi-id').setValue('9599')
    await wrapper.find('form.rebind-form').trigger('submit')
    expect(rebindAnime).toHaveBeenCalledWith(1, 9599)
    routeHolder.route!.params.id = '2'
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 2')
    pendingRebind.resolve({ ...animeOf(1), bangumi_id: 9599 })
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 2')
    expect((wrapper.find('#rebind-bangumi-id').element as HTMLInputElement).value).toBe('9502')
    expect(wrapper.text()).not.toContain('重绑成功')
    wrapper.unmount()
  })

  it('R22B-P1_2 delete/rebind/scan/edit are refused when the shown anime is not the route anime', async () => {
    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(true)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    // 路由变为无效 ID：load 报错但旧番剧 1 仍显示，页面数据与路由不一致。
    routeHolder.route!.params.id = 'abc'
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 1')
    await findButton(wrapper, '删除番剧')!.trigger('click')
    await flushPromises()
    expect(confirmSpy).not.toHaveBeenCalled()
    expect(deleteAnime).not.toHaveBeenCalled()
    await wrapper.find('form.rebind-form').trigger('submit')
    await flushPromises()
    expect(rebindAnime).not.toHaveBeenCalled()
    await findButton(wrapper, '扫描文件')!.trigger('click')
    await flushPromises()
    expect(scanAnime).not.toHaveBeenCalled()
    await findButton(wrapper, '清理失效剧集')!.trigger('click')
    await flushPromises()
    expect(previewMissing).not.toHaveBeenCalled()
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).not.toHaveBeenCalled()
    expect(wrapper.text()).toContain('页面数据与当前番剧不一致')
    wrapper.unmount()
  })

  it('R22B-P1_2 a normal single load, rebind and delete are unaffected', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    asMock(rebindAnime).mockResolvedValue({ ...animeOf(1), bangumi_id: 9599 })
    const wrapper = mountDetail(true)
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 1')
    expect(wrapper.text()).not.toContain('加载中')
    expect(wrapper.findAll('.episode-tile')).toHaveLength(2)
    await wrapper.find('#rebind-bangumi-id').setValue('9599')
    await wrapper.find('form.rebind-form').trigger('submit')
    await flushPromises()
    expect(rebindAnime).toHaveBeenCalledWith(1, 9599)
    expect(wrapper.text()).toContain('重绑成功')
    await findButton(wrapper, '删除番剧')!.trigger('click')
    await flushPromises()
    expect(deleteAnime).toHaveBeenCalledWith(1)
    wrapper.unmount()
  })
})

describe('R22C-P2_2 late save/delete of the old anime do not pollute the new anime page', () => {
  function animeOf(id: number) {
    return {
      id,
      title: `Anime ${id}`,
      title_cn: '',
      bangumi_id: 9500 + id,
      cover: '',
      summary: 'summary',
      ep_count: 4,
      file_path: `dir${id}`,
      created_at: '',
    }
  }

  beforeEach(() => {
    window.localStorage.clear()
    vi.clearAllMocks()
    routeHolder.route!.params.id = '1'
    asMock(getAnime).mockImplementation(async (id: number) => animeOf(id))
    asMock(listEpisodes).mockResolvedValue([ep3, ep4])
    asMock(getAnimeProgress).mockResolvedValue([])
    asMock(deleteAnime).mockResolvedValue(undefined)
    asMock(updateAnime).mockResolvedValue(undefined)
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  function title(wrapper: ReturnType<typeof mount>) {
    return wrapper.find('#detail-title').exists() ? wrapper.find('#detail-title').text() : ''
  }

  function editTitle(wrapper: ReturnType<typeof mount>) {
    return (wrapper.find('#edit-title').element as HTMLInputElement).value
  }

  async function startSaveOfAThenSwitchToB(wrapper: ReturnType<typeof mount>) {
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('A edited')
    await wrapper.find('form.edit-form').trigger('submit')
    expect(updateAnime).toHaveBeenCalledWith(1, expect.objectContaining({ title: 'A edited' }))
    routeHolder.route!.params.id = '2'
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 2')
  }

  it('R22C-P2_2 reviewer scenario 1: a late successful save of A does not close or reload the edit form opened for B', async () => {
    const pendingSave = deferred<void>()
    asMock(updateAnime).mockReturnValue(pendingSave.promise)
    const wrapper = mountDetail(true)
    await startSaveOfAThenSwitchToB(wrapper)
    // 切到 B 后旧表单已清理，B 从干净状态打开自己的编辑表单。
    expect(wrapper.find('form.edit-form').exists()).toBe(false)
    await findButton(wrapper, '编辑信息')!.trigger('click')
    expect(editTitle(wrapper)).toBe('Anime 2')
    expect(findButton(wrapper, '保存修改')).toBeDefined()
    await wrapper.find('#edit-title').setValue('B typing')
    const getAnimeCalls = asMock(getAnime).mock.calls.length

    pendingSave.resolve()
    await flushPromises()
    expect(wrapper.find('form.edit-form').exists()).toBe(true)
    expect(editTitle(wrapper)).toBe('B typing')
    expect(asMock(getAnime).mock.calls.length).toBe(getAnimeCalls)
    expect(title(wrapper)).toBe('Anime 2')
    expect(updateAnime).toHaveBeenCalledTimes(1)
    wrapper.unmount()
  })

  it('R22C-P2_2 a late failed save of A shows no error on B and keeps B form', async () => {
    const pendingSave = deferred<void>()
    asMock(updateAnime).mockReturnValue(pendingSave.promise)
    const wrapper = mountDetail(true)
    await startSaveOfAThenSwitchToB(wrapper)
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('B typing')
    pendingSave.reject(new ApiError(9999, '番剧 1 保存失败'))
    await flushPromises()
    expect(wrapper.text()).not.toContain('番剧 1 保存失败')
    expect(wrapper.find('form.edit-form').exists()).toBe(true)
    expect(editTitle(wrapper)).toBe('B typing')
    wrapper.unmount()
  })

  it('R22C-P2_2 a late save of A does not close a fresh form after switching A→B→A', async () => {
    const pendingSave = deferred<void>()
    asMock(updateAnime).mockReturnValue(pendingSave.promise)
    const wrapper = mountDetail(true)
    await startSaveOfAThenSwitchToB(wrapper)
    routeHolder.route!.params.id = '1'
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 1')
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('A again')
    const getAnimeCalls = asMock(getAnime).mock.calls.length
    pendingSave.resolve()
    await flushPromises()
    expect(wrapper.find('form.edit-form').exists()).toBe(true)
    expect(editTitle(wrapper)).toBe('A again')
    expect(asMock(getAnime).mock.calls.length).toBe(getAnimeCalls)
    wrapper.unmount()
  })

  it('R22C-P2_2 reviewer scenario 2: a late successful delete of A does not navigate away from B', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const pendingDelete = deferred<void>()
    asMock(deleteAnime).mockReturnValue(pendingDelete.promise)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '删除番剧')!.trigger('click')
    expect(deleteAnime).toHaveBeenCalledWith(1)
    routeHolder.route!.params.id = '2'
    await flushPromises()
    expect(title(wrapper)).toBe('Anime 2')
    pendingDelete.resolve()
    await flushPromises()
    expect(routeHolder.router!.replace).not.toHaveBeenCalled()
    expect(routeHolder.router!.push).not.toHaveBeenCalled()
    expect(title(wrapper)).toBe('Anime 2')
    expect(deleteAnime).toHaveBeenCalledTimes(1)
    wrapper.unmount()
  })

  it('R22C-P2_2 a late failed delete of A shows no error on B', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const pendingDelete = deferred<void>()
    asMock(deleteAnime).mockReturnValue(pendingDelete.promise)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '删除番剧')!.trigger('click')
    routeHolder.route!.params.id = '2'
    await flushPromises()
    pendingDelete.reject(new ApiError(9999, '番剧 1 删除失败'))
    await flushPromises()
    expect(wrapper.text()).not.toContain('番剧 1 删除失败')
    expect(routeHolder.router!.replace).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('R22C-P2_2 guard: same-anime save closes the form and reloads, same-anime delete navigates to the list', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('A edited')
    const getAnimeCalls = asMock(getAnime).mock.calls.length
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledWith(1, expect.objectContaining({ title: 'A edited' }))
    expect(wrapper.find('form.edit-form').exists()).toBe(false)
    expect(asMock(getAnime).mock.calls.length).toBe(getAnimeCalls + 1)
    expect(findButton(wrapper, '编辑信息')).toBeDefined()

    asMock(updateAnime).mockRejectedValueOnce(new ApiError(9999, '同番剧保存失败'))
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(wrapper.text()).toContain('同番剧保存失败')
    expect(wrapper.find('form.edit-form').exists()).toBe(true)
    expect(findButton(wrapper, '保存修改')).toBeDefined()

    await findButton(wrapper, '删除番剧')!.trigger('click')
    await flushPromises()
    expect(deleteAnime).toHaveBeenCalledWith(1)
    expect(routeHolder.router!.replace).toHaveBeenCalledWith({ name: 'anime-list' })
    wrapper.unmount()
  })
})

describe('R22D-P2_1 an old save does not close or reset an edit form reopened for the same anime', () => {
  function animeOf(id: number) {
    return {
      id,
      title: `Anime ${id}`,
      title_cn: '',
      bangumi_id: 9500 + id,
      cover: '',
      summary: 'summary',
      ep_count: 4,
      file_path: `dir${id}`,
      created_at: '',
    }
  }

  beforeEach(() => {
    window.localStorage.clear()
    vi.clearAllMocks()
    routeHolder.route!.params.id = '1'
    asMock(getAnime).mockImplementation(async (id: number) => animeOf(id))
    asMock(listEpisodes).mockResolvedValue([ep3, ep4])
    asMock(getAnimeProgress).mockResolvedValue([])
    asMock(updateAnime).mockResolvedValue(undefined)
  })

  afterEach(async () => {
    await drainPendingSaves()
    vi.restoreAllMocks()
  })

  function editTitle(wrapper: ReturnType<typeof mount>) {
    return (wrapper.find('#edit-title').element as HTMLInputElement).value
  }

  async function submitThenCancel(wrapper: ReturnType<typeof mount>) {
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('first edit')
    await wrapper.find('form.edit-form').trigger('submit')
    expect(updateAnime).toHaveBeenCalledWith(1, expect.objectContaining({ title: 'first edit' }))
    await findButton(wrapper, '取消编辑')!.trigger('click')
    expect(wrapper.find('form.edit-form').exists()).toBe(false)
  }

  it('R22D-P2_1 reviewer repro: save → cancel → reopen and type → old save succeeds: the new form stays open with its input', async () => {
    const pendingSave = deferred<void>()
    asMock(updateAnime).mockReturnValueOnce(pendingSave.promise)
    const wrapper = mountDetail(true)
    await submitThenCancel(wrapper)
    await findButton(wrapper, '编辑信息')!.trigger('click')
    expect(findButton(wrapper, '保存修改')).toBeDefined()
    await wrapper.find('#edit-title').setValue('second edit')
    const getAnimeCalls = asMock(getAnime).mock.calls.length

    pendingSave.resolve()
    await flushPromises()
    expect(wrapper.find('form.edit-form').exists()).toBe(true)
    expect(editTitle(wrapper)).toBe('second edit')
    expect(findButton(wrapper, '保存修改')).toBeDefined()
    expect(wrapper.text()).not.toContain('加载中')
    expect(asMock(getAnime).mock.calls.length).toBe(getAnimeCalls)
    wrapper.unmount()
  })

  it('R22D-P2_1 an old save that fails after reopen keeps the new form and its input', async () => {
    const pendingSave = deferred<void>()
    asMock(updateAnime).mockReturnValueOnce(pendingSave.promise)
    const wrapper = mountDetail(true)
    await submitThenCancel(wrapper)
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('second edit')
    pendingSave.reject(new ApiError(9999, '第一次保存失败'))
    await flushPromises()
    expect(wrapper.find('form.edit-form').exists()).toBe(true)
    expect(editTitle(wrapper)).toBe('second edit')
    expect(findButton(wrapper, '保存修改')).toBeDefined()
    wrapper.unmount()
  })

  it('R22D-P2_1 (contract changed in R5) while the first save is in flight a reopened form can be edited but not submitted; after it finishes the user saves again and the form closes', async () => {
    const pendingFirst = saveDeferred()
    const pendingSecond = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise).mockReturnValueOnce(pendingSecond.promise)
    const wrapper = mountDetail(true)
    // 1-2. 第一次保存在途，取消编辑并重新打开。
    await submitThenCancel(wrapper)
    await findButton(wrapper, '编辑信息')!.trigger('click')
    // 3. 可以继续输入，但保存按钮保持禁用。
    await wrapper.find('#edit-title').setValue('second edit')
    expect(editTitle(wrapper)).toBe('second edit')
    const submit = () => wrapper.find('form.edit-form button[type="submit"]').element as HTMLButtonElement
    expect(submit().disabled).toBe(true)
    // 4. 直接触发表单提交也不发出第二次请求。
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(1)
    expect(submit().disabled).toBe(true)

    // 5. 第一次请求完成：释放写锁，不关闭新表单、不清空新输入、不显示旧会话错误，也不自动提交。
    pendingFirst.resolve()
    await flushPromises()
    expect(wrapper.find('form.edit-form').exists()).toBe(true)
    expect(editTitle(wrapper)).toBe('second edit')
    expect(submit().disabled).toBe(false)
    expect(wrapper.find('.error-msg').exists()).toBe(false)
    expect(updateAnime).toHaveBeenCalledTimes(1)

    // 6. 用户再次提交：正常发送第二次保存请求。
    await wrapper.find('form.edit-form').trigger('submit')
    expect(updateAnime).toHaveBeenCalledTimes(2)
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'second edit' }))
    expect(findButton(wrapper, '保存中')).toBeDefined()

    // 7. 第二次保存成功：关闭表单并刷新数据。
    const getAnimeCalls = asMock(getAnime).mock.calls.length
    pendingSecond.resolve()
    await flushPromises()
    expect(wrapper.find('form.edit-form').exists()).toBe(false)
    expect(asMock(getAnime).mock.calls.length).toBe(getAnimeCalls + 1)
    wrapper.unmount()
  })

  it('R22D-P2_1 guard: cancelled without reopening, the old save still refreshes the page and the form stays closed', async () => {
    const pendingSave = deferred<void>()
    asMock(updateAnime).mockReturnValueOnce(pendingSave.promise)
    const wrapper = mountDetail(true)
    await submitThenCancel(wrapper)
    const getAnimeCalls = asMock(getAnime).mock.calls.length
    pendingSave.resolve()
    await flushPromises()
    expect(wrapper.find('form.edit-form').exists()).toBe(false)
    expect(asMock(getAnime).mock.calls.length).toBe(getAnimeCalls + 1)
    wrapper.unmount()
  })
})

describe('R22E-P2_1 saves of the same anime are serialized: no second save while one is in flight', () => {
  function animeOf(id: number) {
    return {
      id,
      title: `Anime ${id}`,
      title_cn: '',
      bangumi_id: 9500 + id,
      cover: '',
      summary: 'summary',
      ep_count: 4,
      file_path: `dir${id}`,
      created_at: '',
    }
  }

  beforeEach(() => {
    window.localStorage.clear()
    vi.clearAllMocks()
    routeHolder.route!.params.id = '1'
    asMock(getAnime).mockImplementation(async (id: number) => animeOf(id))
    asMock(listEpisodes).mockResolvedValue([ep3, ep4])
    asMock(getAnimeProgress).mockResolvedValue([])
    asMock(updateAnime).mockResolvedValue(undefined)
  })

  afterEach(async () => {
    await drainPendingSaves()
    vi.restoreAllMocks()
  })

  function submitButton(wrapper: ReturnType<typeof mount>) {
    return wrapper.find('form.edit-form button[type="submit"]')
  }

  async function submitFirstThenCancelAndReopen(wrapper: ReturnType<typeof mount>) {
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('first edit')
    await wrapper.find('#edit-file-path').setValue('dir1')
    await wrapper.find('form.edit-form').trigger('submit')
    expect(updateAnime).toHaveBeenCalledTimes(1)
    await findButton(wrapper, '取消编辑')!.trigger('click')
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('second edit')
    await wrapper.find('#edit-file-path').setValue('dir2')
  }

  it('R22E-P2_1 reviewer repro: after cancel/reopen the second save is not sent while the first is in flight; once it finishes the second save is sent last', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountDetail(true)
    await submitFirstThenCancelAndReopen(wrapper)
    expect((submitButton(wrapper).element as HTMLButtonElement).disabled).toBe(true)
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(1)

    pendingFirst.resolve()
    await flushPromises()
    expect(wrapper.find('form.edit-form').exists()).toBe(true)
    expect((submitButton(wrapper).element as HTMLButtonElement).disabled).toBe(false)
    // 等待期间输入的新内容不会被自动提交，需用户再次提交。
    expect(updateAnime).toHaveBeenCalledTimes(1)
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(2)
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'second edit', file_path: 'dir2' }))
    expect(wrapper.find('form.edit-form').exists()).toBe(false)
    wrapper.unmount()
  })

  it('R22E-P2_1 a late failure of the first save after reopen shows no error in the new edit session, and the second save then succeeds cleanly', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountDetail(true)
    await submitFirstThenCancelAndReopen(wrapper)
    pendingFirst.reject(new ApiError(9999, '第一次保存失败'))
    await flushPromises()
    expect(wrapper.text()).not.toContain('第一次保存失败')
    expect(wrapper.find('form.edit-form').exists()).toBe(true)
    // 失败同样释放写锁，且不自动提交等待期间的输入。
    expect((submitButton(wrapper).element as HTMLButtonElement).disabled).toBe(false)
    expect(updateAnime).toHaveBeenCalledTimes(1)
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(2)
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'second edit' }))
    expect(wrapper.text()).not.toContain('第一次保存失败')
    expect(wrapper.find('form.edit-form').exists()).toBe(false)
    wrapper.unmount()
  })

  it('R22E-P2_1 the in-flight lock survives unmount and remount of the same anime detail page', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const first = mountDetail(true)
    await flushPromises()
    await findButton(first, '编辑信息')!.trigger('click')
    await first.find('#edit-title').setValue('first edit')
    await first.find('form.edit-form').trigger('submit')
    expect(updateAnime).toHaveBeenCalledTimes(1)
    first.unmount()

    const second = mountDetail(true)
    await flushPromises()
    await findButton(second, '编辑信息')!.trigger('click')
    await second.find('#edit-title').setValue('second edit')
    expect((submitButton(second).element as HTMLButtonElement).disabled).toBe(true)
    await second.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(1)

    pendingFirst.resolve()
    await flushPromises()
    expect((submitButton(second).element as HTMLButtonElement).disabled).toBe(false)
    await second.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(2)
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'second edit' }))
    second.unmount()
  })

  it('R22E-P2_1 switching anime A→B→A does not release the in-flight lock of A early', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('first edit')
    await wrapper.find('form.edit-form').trigger('submit')
    expect(updateAnime).toHaveBeenCalledTimes(1)
    routeHolder.route!.params.id = '2'
    await flushPromises()
    routeHolder.route!.params.id = '1'
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('second edit')
    expect((submitButton(wrapper).element as HTMLButtonElement).disabled).toBe(true)
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(1)

    pendingFirst.resolve()
    await flushPromises()
    expect((submitButton(wrapper).element as HTMLButtonElement).disabled).toBe(false)
    expect(updateAnime).toHaveBeenCalledTimes(1)
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(2)
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'second edit' }))
    wrapper.unmount()
  })

  it('R22E-P2_1 guard: the lock is per anime and a normal single save still closes the form and reloads', async () => {
    const pendingA = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingA.promise)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('form.edit-form').trigger('submit')
    routeHolder.route!.params.id = '2'
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    expect((submitButton(wrapper).element as HTMLButtonElement).disabled).toBe(false)
    const getAnimeCalls = asMock(getAnime).mock.calls.length
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenLastCalledWith(2, expect.objectContaining({ title: 'Anime 2' }))
    expect(wrapper.find('form.edit-form').exists()).toBe(false)
    expect(asMock(getAnime).mock.calls.length).toBe(getAnimeCalls + 1)
    pendingA.resolve()
    await flushPromises()
    wrapper.unmount()
  })
})

describe('R22F-P2_1 a reopened edit form merges the earlier successful save into the fields the user has not changed', () => {
  function animeOf(id: number) {
    return {
      id,
      title: `Anime ${id}`,
      title_cn: '',
      bangumi_id: 9500 + id,
      cover: '',
      summary: 'summary',
      ep_count: 4,
      file_path: `dir${id}`,
      created_at: '',
    }
  }

  beforeEach(() => {
    window.localStorage.clear()
    vi.clearAllMocks()
    routeHolder.route!.params.id = '1'
    asMock(getAnime).mockImplementation(async (id: number) => animeOf(id))
    asMock(listEpisodes).mockResolvedValue([ep3, ep4])
    asMock(getAnimeProgress).mockResolvedValue([])
    asMock(updateAnime).mockResolvedValue(undefined)
  })

  afterEach(async () => {
    await drainPendingSaves()
    vi.restoreAllMocks()
  })

  function field(wrapper: ReturnType<typeof mount>, id: string) {
    return (wrapper.find(id).element as HTMLInputElement).value
  }

  function submitDisabled(wrapper: ReturnType<typeof mount>) {
    return (wrapper.find('form.edit-form button[type="submit"]').element as HTMLButtonElement).disabled
  }

  // 第一次保存：按 edits 修改并提交，请求挂起；随后取消编辑。
  async function firstSaveThenCancel(wrapper: ReturnType<typeof mount>, edits: Record<string, string | number>) {
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    for (const [selector, value] of Object.entries(edits)) await wrapper.find(selector).setValue(value)
    await wrapper.find('form.edit-form').trigger('submit')
    expect(updateAnime).toHaveBeenCalledTimes(1)
    await findButton(wrapper, '取消编辑')!.trigger('click')
  }

  it('R22F-P2_1 reviewer repro: title saved first, only summary edited in the reopened form → final payload keeps the first title', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountDetail(true)
    await firstSaveThenCancel(wrapper, { '#edit-title': 'first edit' })
    await findButton(wrapper, '编辑信息')!.trigger('click')
    expect(field(wrapper, '#edit-title')).toBe('Anime 1')
    await wrapper.find('#edit-summary').setValue('second summary')

    pendingFirst.resolve()
    await flushPromises()
    expect(field(wrapper, '#edit-title')).toBe('first edit')
    expect(field(wrapper, '#edit-summary')).toBe('second summary')
    // 合并后不自动提交。
    expect(updateAnime).toHaveBeenCalledTimes(1)
    expect(submitDisabled(wrapper)).toBe(false)

    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(2)
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'first edit', summary: 'second summary' }))
    wrapper.unmount()
  })

  it('R22F-P2_1 when both sessions edit the same field, the reopened form keeps the user input', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountDetail(true)
    await firstSaveThenCancel(wrapper, { '#edit-title': 'first edit', '#edit-summary': 'first summary' })
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('second title')
    pendingFirst.resolve()
    await flushPromises()
    expect(field(wrapper, '#edit-title')).toBe('second title')
    expect(field(wrapper, '#edit-summary')).toBe('first summary')
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'second title', summary: 'first summary' }))
    wrapper.unmount()
  })

  it('R22F-P2_1 all untouched fields (title_cn, episode count, directory) are merged, edited ones kept', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountDetail(true)
    await firstSaveThenCancel(wrapper, { '#edit-title-cn': '中文名', '#edit-ep-count': 12, '#edit-file-path': 'dir9' })
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-summary').setValue('second summary')
    pendingFirst.resolve()
    await flushPromises()
    expect(field(wrapper, '#edit-title-cn')).toBe('中文名')
    expect(field(wrapper, '#edit-ep-count')).toBe('12')
    expect(field(wrapper, '#edit-file-path')).toBe('dir9')
    expect(field(wrapper, '#edit-summary')).toBe('second summary')
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenLastCalledWith(1, {
      title: 'Anime 1',
      title_cn: '中文名',
      summary: 'second summary',
      ep_count: 12,
      file_path: 'dir9',
    })
    wrapper.unmount()
  })

  it('R22F-P2_1 a failed first save merges nothing: the reopened form keeps the pre-save values', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountDetail(true)
    await firstSaveThenCancel(wrapper, { '#edit-title': 'first edit' })
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-summary').setValue('second summary')
    pendingFirst.reject(new ApiError(9999, '第一次保存失败'))
    await flushPromises()
    expect(field(wrapper, '#edit-title')).toBe('Anime 1')
    expect(field(wrapper, '#edit-summary')).toBe('second summary')
    expect(updateAnime).toHaveBeenCalledTimes(1)
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'Anime 1', summary: 'second summary' }))
    wrapper.unmount()
  })

  it('R22F-P2_1 after the merge, cancelling and reopening again starts from the saved data, not the stale page data', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountDetail(true)
    await firstSaveThenCancel(wrapper, { '#edit-title': 'first edit' })
    await findButton(wrapper, '编辑信息')!.trigger('click')
    pendingFirst.resolve()
    await flushPromises()
    await findButton(wrapper, '取消编辑')!.trigger('click')
    expect(wrapper.find('#detail-title').text()).toBe('first edit')
    await findButton(wrapper, '编辑信息')!.trigger('click')
    expect(field(wrapper, '#edit-title')).toBe('first edit')
    await wrapper.find('#edit-summary').setValue('second summary')
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'first edit', summary: 'second summary' }))
    wrapper.unmount()
  })

  it('R22F-P2_1 the merge also reaches a form reopened after unmount/remount of the same anime page', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const first = mountDetail(true)
    await flushPromises()
    await findButton(first, '编辑信息')!.trigger('click')
    await first.find('#edit-title').setValue('first edit')
    await first.find('form.edit-form').trigger('submit')
    first.unmount()

    const second = mountDetail(true)
    await flushPromises()
    await findButton(second, '编辑信息')!.trigger('click')
    await second.find('#edit-summary').setValue('second summary')
    expect(submitDisabled(second)).toBe(true)
    pendingFirst.resolve()
    await flushPromises()
    expect(field(second, '#edit-title')).toBe('first edit')
    expect(field(second, '#edit-summary')).toBe('second summary')
    expect(updateAnime).toHaveBeenCalledTimes(1)
    await second.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'first edit', summary: 'second summary' }))
    second.unmount()
  })

  it('R22F-P2_1 the merge also reaches a form reopened after switching A→B→A', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('first edit')
    await wrapper.find('form.edit-form').trigger('submit')
    routeHolder.route!.params.id = '2'
    await flushPromises()
    routeHolder.route!.params.id = '1'
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-summary').setValue('second summary')
    pendingFirst.resolve()
    await flushPromises()
    expect(field(wrapper, '#edit-title')).toBe('first edit')
    expect(updateAnime).toHaveBeenCalledTimes(1)
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenLastCalledWith(1, expect.objectContaining({ title: 'first edit', summary: 'second summary' }))
    wrapper.unmount()
  })

  it('R22F-P2_1 a save of another anime is not merged into the open form', async () => {
    const pendingA = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingA.promise)
    const wrapper = mountDetail(true)
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('A edited')
    await wrapper.find('form.edit-form').trigger('submit')
    routeHolder.route!.params.id = '2'
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    pendingA.resolve()
    await flushPromises()
    expect(field(wrapper, '#edit-title')).toBe('Anime 2')
    expect(wrapper.find('#detail-title').text()).toBe('Anime 2')
    wrapper.unmount()
  })
})

describe('R22G-P2_2 a detail load that overlaps a successful save of the same anime does not bring back the old fields', () => {
  function animeOf(id: number) {
    return {
      id,
      title: `Anime ${id}`,
      title_cn: '',
      bangumi_id: 9500 + id,
      cover: '',
      summary: 'summary',
      ep_count: 4,
      file_path: `dir${id}`,
      created_at: '',
    }
  }

  beforeEach(() => {
    window.localStorage.clear()
    vi.clearAllMocks()
    routeHolder.route!.params.id = '1'
    asMock(getAnime).mockImplementation(async (id: number) => animeOf(id))
    asMock(listEpisodes).mockResolvedValue([ep3, ep4])
    asMock(getAnimeProgress).mockResolvedValue([])
    asMock(updateAnime).mockResolvedValue(undefined)
  })

  // 本组挂载的页面统一登记：用例中途失败时 afterEach 也会卸载，避免残留实例的广播监听与路由侦听干扰后续用例。
  const wrappers: ReturnType<typeof mount>[] = []
  function mountTracked() {
    const wrapper = mountDetail(true)
    wrappers.push(wrapper)
    return wrapper
  }

  afterEach(async () => {
    for (const wrapper of wrappers.splice(0)) {
      try {
        wrapper.unmount()
      } catch {
        // 用例内已卸载。
      }
    }
    await drainPendingSaves()
    vi.restoreAllMocks()
  })

  function field(wrapper: ReturnType<typeof mount>, id: string) {
    return (wrapper.find(id).element as HTMLInputElement).value
  }

  // 步骤 1：修改标题与文件目录并提交，保存请求挂起。
  async function firstSave(wrapper: ReturnType<typeof mount>) {
    await flushPromises()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('#edit-title').setValue('first edit')
    await wrapper.find('#edit-file-path').setValue('new-dir')
    await wrapper.find('form.edit-form').trigger('submit')
    expect(updateAnime).toHaveBeenCalledTimes(1)
  }

  // 步骤 6：只改简介再保存，核对发往后端的最终字段。
  async function secondSaveOnlySummary(wrapper: ReturnType<typeof mount>) {
    expect(wrapper.find('#detail-title').text()).toBe('first edit')
    await findButton(wrapper, '编辑信息')!.trigger('click')
    expect(field(wrapper, '#edit-title')).toBe('first edit')
    expect(field(wrapper, '#edit-file-path')).toBe('new-dir')
    await wrapper.find('#edit-summary').setValue('second summary')
    await wrapper.find('form.edit-form').trigger('submit')
    await flushPromises()
    expect(updateAnime).toHaveBeenCalledTimes(2)
    expect(updateAnime).toHaveBeenLastCalledWith(1, {
      title: 'first edit',
      title_cn: '',
      summary: 'second summary',
      ep_count: 4,
      file_path: 'new-dir',
    })
  }

  it('R22G-P2_2 reviewer repro (detail request delayed): save → leave and re-enter → save succeeds while loading → old detail lands → second save keeps title and directory', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const first = mountTracked()
    await firstSave(first)
    first.unmount()

    const lateDetail = deferred<ReturnType<typeof animeOf>>()
    asMock(getAnime).mockImplementationOnce(() => lateDetail.promise)
    const second = mountTracked()
    await flushPromises()
    expect(second.text()).toContain('加载中')
    pendingFirst.resolve()
    await flushPromises()
    // 详情响应在保存前生成（旧数据），但在保存成功之后才返回。
    lateDetail.resolve(animeOf(1))
    await flushPromises()
    expect(second.text()).not.toContain('加载中')
    await secondSaveOnlySummary(second)
    second.unmount()
  })

  it('R22G-P2_2 reviewer repro (progress request delayed): the detail already returned old data, the save succeeds before the load finishes', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const first = mountTracked()
    await firstSave(first)
    first.unmount()

    const lateProgress = deferred<never[]>()
    asMock(getAnimeProgress).mockImplementationOnce(() => lateProgress.promise)
    const second = mountTracked()
    await flushPromises()
    expect(second.text()).toContain('加载中')
    pendingFirst.resolve()
    await flushPromises()
    lateProgress.resolve([])
    await flushPromises()
    await secondSaveOnlySummary(second)
    second.unmount()
  })

  it('R22G-P2_2 a reload in flight on the same mounted page (A→B→A) also keeps the fields saved meanwhile', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const wrapper = mountTracked()
    await firstSave(wrapper)
    routeHolder.route!.params.id = '2'
    await flushPromises()
    const lateDetail = deferred<ReturnType<typeof animeOf>>()
    asMock(getAnime).mockImplementationOnce(() => lateDetail.promise)
    routeHolder.route!.params.id = '1'
    await flushPromises()
    pendingFirst.resolve()
    await flushPromises()
    lateDetail.resolve(animeOf(1))
    await flushPromises()
    await secondSaveOnlySummary(wrapper)
    wrapper.unmount()
  })

  it('R22G-P2_2 guard: a load started after the save finished uses the server data as is', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const first = mountTracked()
    await firstSave(first)
    first.unmount()
    pendingFirst.resolve()
    await flushPromises()
    // 保存完成后才开始的加载：服务器已有更新的数据（例如其他客户端改名），不得被本页旧的保存值覆盖。
    asMock(getAnime).mockImplementation(async (id: number) => ({ ...animeOf(id), title: 'renamed later', file_path: 'later-dir' }))
    const second = mountTracked()
    await flushPromises()
    expect(second.find('#detail-title').text()).toBe('renamed later')
    await findButton(second, '编辑信息')!.trigger('click')
    expect(field(second, '#edit-file-path')).toBe('later-dir')
    second.unmount()
  })

  it('R22G-P2_2 guard: a save that fails while the remounted page is loading merges nothing', async () => {
    const pendingFirst = saveDeferred()
    asMock(updateAnime).mockReturnValueOnce(pendingFirst.promise)
    const first = mountTracked()
    await firstSave(first)
    first.unmount()
    const lateDetail = deferred<ReturnType<typeof animeOf>>()
    asMock(getAnime).mockImplementationOnce(() => lateDetail.promise)
    const second = mountTracked()
    await flushPromises()
    pendingFirst.reject(new ApiError(9999, '第一次保存失败'))
    await flushPromises()
    lateDetail.resolve(animeOf(1))
    await flushPromises()
    expect(second.find('#detail-title').text()).toBe('Anime 1')
    await findButton(second, '编辑信息')!.trigger('click')
    expect(field(second, '#edit-file-path')).toBe('dir1')
    second.unmount()
  })
})
