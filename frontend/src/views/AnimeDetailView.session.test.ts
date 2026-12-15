import { flushPromises, mount } from '@vue/test-utils'
import type { AxiosAdapter, AxiosResponse } from 'axios'
import { createPinia, setActivePinia } from 'pinia'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import AnimeDetailView from './AnimeDetailView.vue'
import api, { TOKEN_STORAGE_KEY } from '../api'
import { deleteMissing, previewMissing } from '../api/anime'
import { useAuthStore } from '../stores/auth'

vi.mock('vue-router', async () => {
  const { reactive } = await import('vue')
  const route = reactive({ params: { id: '1' } })
  return {
    useRoute: () => route,
    useRouter: () => ({ push: vi.fn(), replace: vi.fn() }),
  }
})

// 真实 axios 实例与请求拦截器：请求替身在拦截器之后才看到请求头，即“实际发出”的凭据。
type Sent = { url: string; method: string; authorization: unknown; respond: (body: unknown) => void }

const anime = {
  id: 1,
  title: 'Anime 1',
  title_cn: '',
  bangumi_id: 9501,
  cover: '',
  summary: 'summary',
  ep_count: 4,
  file_path: 'dir1',
  created_at: '',
}
const ep3 = { id: 30, anime_id: 1, ep_number: 3, title: '', file_path: 'ep03.mkv', duration: 1440 }
const ep4 = { id: 40, anime_id: 1, ep_number: 4, title: '', file_path: 'ep04.mkv', duration: 1440 }
const preview = {
  anime_id: 1,
  revision: 'rev-a',
  items: [{ episode_id: 30, ep_number: 3, file_name: 'ep03.mkv', progress_count: 1, pending_count: 1 }],
}

function ok(data: unknown) {
  return { code: 0, message: 'ok', data }
}

describe('R22H-P2_2 missing-episode cleanup requests are bound to the session that previewed and confirmed', () => {
  const originalAdapter = api.defaults.adapter
  let sent: Sent[]

  // 详情加载类请求立即应答；清理预览与清理请求挂起到测试放行，便于观察请求头。
  beforeEach(() => {
    sent = []
    window.localStorage.clear()
    const adapter: AxiosAdapter = (config) =>
      new Promise<AxiosResponse>((resolve) => {
        const url = config.url ?? ''
        const respond = (body: unknown) =>
          resolve({ data: body, status: 200, statusText: '', headers: {}, config } as AxiosResponse)
        const entry: Sent = { url, method: config.method ?? '', authorization: config.headers?.Authorization, respond }
        sent.push(entry)
        if (url === '/animes/1') respond(ok(anime))
        else if (url === '/animes/1/episodes') respond(ok([ep3, ep4]))
        else if (url === '/progress/anime/1') respond(ok([]))
      })
    api.defaults.adapter = adapter
    vi.spyOn(console, 'error').mockImplementation(() => undefined)
    vi.spyOn(window, 'confirm').mockReturnValue(true)
  })

  afterEach(() => {
    api.defaults.adapter = originalAdapter
    vi.restoreAllMocks()
    window.localStorage.clear()
  })

  function mountAsA() {
    const pinia = createPinia()
    setActivePinia(pinia)
    useAuthStore().setSession('fixture-A', { id: 1, username: 'a', is_admin: true, created_at: '' })
    return mount(AnimeDetailView, { global: { plugins: [pinia] } })
  }

  function button(wrapper: ReturnType<typeof mount>, text: string) {
    return wrapper.findAll('button').find((b) => b.text().includes(text))!
  }

  function findSent(url: string) {
    return sent.find((entry) => entry.url === url)
  }

  // 同步点击：处理函数同步执行到发出请求为止，请求拦截器尚未运行。
  function clickSync(wrapper: ReturnType<typeof mount>, text: string) {
    ;(button(wrapper, text).element as HTMLButtonElement).click()
  }

  async function previewAsA(wrapper: ReturnType<typeof mount>) {
    clickSync(wrapper, '清理失效剧集')
    await flushPromises()
    findSent('/admin/animes/1/missing')!.respond(ok(preview))
    await flushPromises()
    expect(button(wrapper, '确认清理')).toBeDefined()
  }

  it('R22H-P2_2 reviewer repro (preview): another tab switches to B right after A clicks preview — the preview request still carries A', async () => {
    const wrapper = mountAsA()
    await flushPromises()
    clickSync(wrapper, '清理失效剧集')
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'fixture-B')
    await flushPromises()
    const request = findSent('/admin/animes/1/missing')
    expect(request).toBeDefined()
    expect(request!.authorization).toBe('Bearer fixture-A')
    request!.respond(ok(preview))
    await flushPromises()
    // 既有行为：会话已变，迟到的预览不写回页面。
    expect(wrapper.text()).toContain('登录会话已变化，请重新预览')
    expect(wrapper.text()).not.toContain('确认清理')
    wrapper.unmount()
  })

  it('R22H-P2_2 reviewer repro (cleanup): another tab switches to B right after A confirms — the cleanup request still carries A', async () => {
    const wrapper = mountAsA()
    await flushPromises()
    await previewAsA(wrapper)
    clickSync(wrapper, '确认清理')
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'fixture-B')
    await flushPromises()
    const request = findSent('/admin/animes/1/missing/cleanup')
    expect(request).toBeDefined()
    expect(request!.method).toBe('post')
    expect(request!.authorization).toBe('Bearer fixture-A')
    request!.respond(ok({ deleted: 1 }))
    await flushPromises()
    expect(wrapper.text()).toContain('登录会话已变化，请重新预览')
    expect(wrapper.text()).not.toContain('已清理')
    wrapper.unmount()
  })

  it('R22H-P2_2 guard: a switch between preview and confirm sends no cleanup request at all', async () => {
    const wrapper = mountAsA()
    await flushPromises()
    await previewAsA(wrapper)
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'fixture-B')
    clickSync(wrapper, '确认清理')
    await flushPromises()
    expect(findSent('/admin/animes/1/missing/cleanup')).toBeUndefined()
    expect(wrapper.text()).toContain('登录会话已变化，请重新预览')
    wrapper.unmount()
  })

  it('R22H-P2_2 guard: the normal single-account flow sends preview and cleanup with A and shows the result', async () => {
    const wrapper = mountAsA()
    await flushPromises()
    await previewAsA(wrapper)
    expect(findSent('/admin/animes/1/missing')!.authorization).toBe('Bearer fixture-A')
    clickSync(wrapper, '确认清理')
    await flushPromises()
    const request = findSent('/admin/animes/1/missing/cleanup')!
    expect(request.authorization).toBe('Bearer fixture-A')
    request.respond(ok({ deleted: 1 }))
    await flushPromises()
    expect(wrapper.text()).toContain('已清理 1 集失效剧集')
    wrapper.unmount()
  })

  it('R22H-P2_2 api: previewMissing/deleteMissing keep the token captured at call time and accept an explicit session token', async () => {
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'fixture-A')
    const p1 = previewMissing(1)
    const d1 = deleteMissing(1, 'rev-a', [30])
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'fixture-B')
    const p2 = previewMissing(1, 'fixture-A')
    await flushPromises()
    const previews = sent.filter((entry) => entry.url === '/admin/animes/1/missing')
    expect(previews.map((entry) => entry.authorization)).toEqual(['Bearer fixture-A', 'Bearer fixture-A'])
    expect(findSent('/admin/animes/1/missing/cleanup')!.authorization).toBe('Bearer fixture-A')
    for (const entry of sent) entry.respond(ok(entry.url.endsWith('cleanup') ? { deleted: 1 } : preview))
    await Promise.all([p1, d1, p2])
  })

  it('R22H-P2_2 api guard: without any stored token no Authorization is sent (default behaviour unchanged)', async () => {
    const p = previewMissing(1)
    await flushPromises()
    expect(findSent('/admin/animes/1/missing')!.authorization).toBeUndefined()
    findSent('/admin/animes/1/missing')!.respond(ok(preview))
    await p
  })

  describe('R22I-P3_1 the detail page passes its recorded session token instead of letting the API re-read storage', () => {
    // 模拟评审的做法：第 n 次读取 token 之后，另一标签页把存储里的凭据真正换成 B。
    // 替身必须挂在应用实际读取的存储对象上：jsdom 的 localStorage 方法在 Storage.prototype 上；
    // Node 26 下 src/test/setup.ts 安装的内存存储替身是普通对象，方法是它自己的属性，
    // 只监听 Storage.prototype 时调用次数为 0、切换不会发生，测试会空转通过。
    function switchToBAfterReads(n: number) {
      const storage = window.localStorage
      const owner: Storage = Object.prototype.hasOwnProperty.call(storage, 'getItem') ? storage : Object.getPrototypeOf(storage)
      const realGetItem = owner.getItem
      const realSetItem = storage.setItem.bind(storage)
      const state = { reads: 0, switched: false }
      vi.spyOn(owner, 'getItem').mockImplementation(function (this: Storage, key: string) {
        const value = realGetItem.call(this, key)
        if (key === TOKEN_STORAGE_KEY) {
          state.reads += 1
          if (state.reads === n) {
            realSetItem(TOKEN_STORAGE_KEY, 'fixture-B')
            state.switched = true
          }
        }
        return value
      })
      return state
    }

    // 切换确实发生：替身观察到了第 n 次之后的读取，存储里的凭据已是 B。
    function expectSwitchHappened(state: { reads: number; switched: boolean }, n: number) {
      expect(state.switched).toBe(true)
      expect(state.reads).toBeGreaterThan(n)
      expect(window.localStorage.getItem(TOKEN_STORAGE_KEY)).toBe('fixture-B')
    }

    it('R22I-P3_1 reviewer repro (preview): the token changes right after the page records it — the preview still carries A', async () => {
      const wrapper = mountAsA()
      await flushPromises()
      // 页面记录会话 token 读 1 次，紧接着凭据被换成 B。
      const state = switchToBAfterReads(1)
      clickSync(wrapper, '清理失效剧集')
      await flushPromises()
      const request = findSent('/admin/animes/1/missing')!
      expect(request.authorization).toBe('Bearer fixture-A')
      expectSwitchHappened(state, 1)
      request.respond(ok(preview))
      await flushPromises()
      // 页面也感知到了会话变化：迟到的预览不写回。
      expect(wrapper.text()).toContain('登录会话已变化，请重新预览')
      wrapper.unmount()
    })

    it('R22I-P3_1 reviewer repro (cleanup): the token changes right after the page re-checks it before sending — the cleanup still carries A', async () => {
      const wrapper = mountAsA()
      await flushPromises()
      await previewAsA(wrapper)
      // 确认前复核 1 次 + 发送前紧邻复核 1 次，紧接着凭据被换成 B。
      const state = switchToBAfterReads(2)
      clickSync(wrapper, '确认清理')
      await flushPromises()
      const request = findSent('/admin/animes/1/missing/cleanup')!
      expect(request).toBeDefined()
      expect(request.authorization).toBe('Bearer fixture-A')
      expectSwitchHappened(state, 2)
      request.respond(ok({ deleted: 1 }))
      await flushPromises()
      expect(wrapper.text()).toContain('登录会话已变化，请重新预览')
      expect(wrapper.text()).not.toContain('已清理')
      wrapper.unmount()
    })

    it('R22I-P3_1 guard: a page that recorded no session token sends the preview without Authorization', async () => {
      const wrapper = mountAsA()
      await flushPromises()
      window.localStorage.removeItem(TOKEN_STORAGE_KEY)
      clickSync(wrapper, '清理失效剧集')
      await flushPromises()
      const request = findSent('/admin/animes/1/missing')!
      expect(request.authorization).toBeUndefined()
      request.respond(ok(preview))
      await flushPromises()
      wrapper.unmount()
    })
  })
})
