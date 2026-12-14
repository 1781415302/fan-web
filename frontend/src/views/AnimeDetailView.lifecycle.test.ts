import { flushPromises, mount } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { defineComponent, h } from 'vue'
import { createMemoryHistory, createRouter, RouterView, type Router } from 'vue-router'

import AnimeDetailView from './AnimeDetailView.vue'
import { ApiError } from '../api'
import { deleteAnime, getAnime, listEpisodes, scanAnime, updateAnime } from '../api/anime'
import { getAnimeProgress } from '../api/progress'
import { useAuthStore } from '../stores/auth'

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

const ep3 = { id: 30, anime_id: 1, ep_number: 3, title: '', file_path: 'ep03.mkv', duration: 1440 }
const ep4 = { id: 40, anime_id: 1, ep_number: 4, title: '', file_path: 'ep04.mkv', duration: 1440 }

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

const Stub = (name: string) => defineComponent({ name, render: () => h('div', { class: name }, name) })
const Root = defineComponent({ render: () => h(RouterView) })

// 使用真实 vue-router 内存路由：详情页 → 继续播放进入同一番剧的播放页，详情页随之卸载。
async function mountWithRouter() {
  const router: Router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: '/animes', name: 'anime-list', component: Stub('list-stub') },
      { path: '/animes/:id', name: 'anime-detail', component: AnimeDetailView },
      { path: '/animes/:id/watch/:epId', name: 'watch', component: Stub('watch-stub') },
    ],
  })
  const pinia = createPinia()
  setActivePinia(pinia)
  useAuthStore().setSession('tok', { id: 1, username: 'u', is_admin: true, created_at: '' })
  await router.push('/animes/1')
  await router.isReady()
  const wrapper = mount(Root, { global: { plugins: [pinia, router] } })
  await flushPromises()
  return { router, wrapper }
}

function findButton(wrapper: ReturnType<typeof mount>, text: string) {
  return wrapper.findAll('button').find((button) => button.text().includes(text))
}

async function goWatch(router: Router, wrapper: ReturnType<typeof mount>) {
  await findButton(wrapper, '继续播放')!.trigger('click')
  await flushPromises()
  expect(router.currentRoute.value.name).toBe('watch')
  expect(router.currentRoute.value.params.id).toBe('1')
  expect(wrapper.find('.watch-stub').exists()).toBe(true)
  expect(wrapper.findComponent(AnimeDetailView).exists()).toBe(false)
}

describe('R22D-P2_2 in-flight detail operations are invalidated when the detail page unmounts', () => {
  beforeEach(() => {
    window.localStorage.clear()
    vi.clearAllMocks()
    asMock(getAnime).mockImplementation(async (id: number) => animeOf(id))
    asMock(listEpisodes).mockResolvedValue([ep3, ep4])
    asMock(getAnimeProgress).mockResolvedValue([])
    asMock(deleteAnime).mockResolvedValue(undefined)
    asMock(updateAnime).mockResolvedValue(undefined)
    asMock(scanAnime).mockResolvedValue({ scanned: 2, episodes: [ep3, ep4] })
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  it('R22D-P2_2 reviewer repro: delete in flight → continue watching the same anime → late delete success does not redirect the player', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const pendingDelete = deferred<void>()
    asMock(deleteAnime).mockReturnValue(pendingDelete.promise)
    const { router, wrapper } = await mountWithRouter()
    await findButton(wrapper, '删除番剧')!.trigger('click')
    expect(deleteAnime).toHaveBeenCalledWith(1)
    await goWatch(router, wrapper)

    pendingDelete.resolve()
    await flushPromises()
    expect(router.currentRoute.value.name).toBe('watch')
    expect(wrapper.find('.watch-stub').exists()).toBe(true)
    wrapper.unmount()
  })

  it('R22D-P2_2 a late delete failure after unmount neither redirects nor throws', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const pendingDelete = deferred<void>()
    asMock(deleteAnime).mockReturnValue(pendingDelete.promise)
    const { router, wrapper } = await mountWithRouter()
    await findButton(wrapper, '删除番剧')!.trigger('click')
    await goWatch(router, wrapper)
    pendingDelete.reject(new ApiError(9999, '删除失败'))
    await flushPromises()
    expect(router.currentRoute.value.name).toBe('watch')
    wrapper.unmount()
  })

  it('R22D-P2_2 a late save success after unmount does not reload the detail data', async () => {
    const pendingSave = deferred<void>()
    asMock(updateAnime).mockReturnValue(pendingSave.promise)
    const { router, wrapper } = await mountWithRouter()
    await findButton(wrapper, '编辑信息')!.trigger('click')
    await wrapper.find('form.edit-form').trigger('submit')
    expect(updateAnime).toHaveBeenCalledWith(1, expect.objectContaining({ title: 'Anime 1' }))
    await goWatch(router, wrapper)
    const getAnimeCalls = asMock(getAnime).mock.calls.length
    pendingSave.resolve()
    await flushPromises()
    expect(asMock(getAnime).mock.calls.length).toBe(getAnimeCalls)
    expect(router.currentRoute.value.name).toBe('watch')
    wrapper.unmount()
  })

  it('R22D-P2_2 a late scan result after unmount does not trigger a progress refresh', async () => {
    const pendingScan = deferred<{ scanned: number; episodes: typeof ep3[] }>()
    asMock(scanAnime).mockReturnValue(pendingScan.promise)
    const { router, wrapper } = await mountWithRouter()
    await findButton(wrapper, '扫描文件')!.trigger('click')
    expect(scanAnime).toHaveBeenCalledWith(1)
    await goWatch(router, wrapper)
    const progressCalls = asMock(getAnimeProgress).mock.calls.length
    pendingScan.resolve({ scanned: 2, episodes: [ep3, ep4] })
    await flushPromises()
    expect(asMock(getAnimeProgress).mock.calls.length).toBe(progressCalls)
    wrapper.unmount()
  })

  it('R22D-P2_2 guard: staying on the detail page, a successful delete still navigates to the list', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const { router, wrapper } = await mountWithRouter()
    await findButton(wrapper, '删除番剧')!.trigger('click')
    await flushPromises()
    expect(deleteAnime).toHaveBeenCalledWith(1)
    expect(router.currentRoute.value.name).toBe('anime-list')
    expect(wrapper.find('.list-stub').exists()).toBe(true)
    wrapper.unmount()
  })
})
