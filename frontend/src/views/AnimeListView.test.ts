import { flushPromises, mount } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import { beforeEach, describe, expect, it, vi } from 'vitest'

import { ApiError } from '../api'
import InboxFileCard from '../components/InboxFileCard.vue'
import { useAuthStore } from '../stores/auth'
import type { ScanJob, UnidentifiedFile } from '../types/library'
import { buildInboxIndex, siblingCount, siblingNames } from '../composables/inboxIndex'
import AnimeListView from './AnimeListView.vue'

vi.mock('vue-router', () => ({
  useRouter: () => ({ push: vi.fn() }),
}))

vi.mock('../api/anime', () => ({
  listAnimes: vi.fn(),
  createAnime: vi.fn(),
  scanAnime: vi.fn(),
}))
vi.mock('../api/library', async (importOriginal) => {
  // 保留真实的 ConfirmInboxError（视图用 instanceof 区分 reason），只替换网络函数。
  const actual = await importOriginal<typeof import('../api/library')>()
  return {
    ...actual,
    startLibraryScan: vi.fn(),
    getLibraryScan: vi.fn(),
    listUnidentified: vi.fn(),
    confirmInbox: vi.fn(),
  }
})
vi.mock('../api/bangumi', () => ({
  searchBangumi: vi.fn(),
}))

function unidentifiedFile(
  overrides: Partial<UnidentifiedFile> & Pick<UnidentifiedFile, 'file_name' | 'reason'>,
): UnidentifiedFile {
  return {
    file_path: 'dir',
    candidates: [],
    ...overrides,
  }
}

function mountList(isAdmin: boolean) {
  const pinia = createPinia()
  setActivePinia(pinia)
  if (isAdmin) {
    const store = useAuthStore()
    store.setSession('tok', { id: 1, username: 'u', is_admin: true, created_at: '' })
  }
  return mount(AnimeListView, { global: { plugins: [pinia] } })
}

async function mockedAnimeApi() {
  return import('../api/anime')
}

async function mockedLibraryApi() {
  return import('../api/library')
}

async function mockedBangumiApi() {
  return import('../api/bangumi')
}

function asMock(fn: unknown) {
  return fn as unknown as ReturnType<typeof vi.fn>
}

const sampleAnime = {
  id: 42,
  title: 'Show',
  title_cn: '番剧',
  bangumi_id: 101,
  cover: '',
  summary: '',
  ep_count: 12,
  file_path: 'ShowDir',
  created_at: '',
}

const sharedCandidates = [
  { id: 101, name: 'Show', name_cn: '候选番剧', score: 0.91 },
  { id: 102, name: 'Other', name_cn: '', score: 0.55 },
]

function threeSiblingFiles(): UnidentifiedFile[] {
  return [
    unidentifiedFile({
      file_name: 'ep01.mkv',
      reason: 'ambiguous',
      file_path: 'ShowDir',
      candidates: sharedCandidates,
    }),
    unidentifiedFile({
      file_name: 'ep02.mkv',
      reason: 'ambiguous',
      file_path: 'ShowDir',
      candidates: sharedCandidates,
    }),
    unidentifiedFile({
      file_name: 'ep03.mkv',
      reason: 'ambiguous',
      file_path: 'ShowDir',
      candidates: sharedCandidates,
    }),
  ]
}

function doneJob(unidentified: UnidentifiedFile[]): ScanJob {
  return {
    state: 'done',
    result: {
      total_files: unidentified.length,
      skipped: 0,
      new_animes: 0,
      new_episodes: 0,
      unidentified,
    },
  }
}

async function mockUnidentifiedPage(unidentified: UnidentifiedFile[]) {
  const { listUnidentified } = await mockedLibraryApi()
  asMock(listUnidentified).mockResolvedValue({
    items: unidentified,
    total: unidentified.length,
    page: 1,
    page_size: 100,
  })
}

async function scanAsAdmin(unidentified: UnidentifiedFile[]) {
  const { startLibraryScan, getLibraryScan } = await mockedLibraryApi()
  asMock(startLibraryScan).mockResolvedValue({ state: 'running' })
  asMock(getLibraryScan).mockResolvedValue(doneJob(unidentified))
  const wrapper = mountList(true)
  await flushPromises()
  await mockUnidentifiedPage(unidentified)
  const scanBtn = wrapper.findAll('button').find((btn) => btn.text().includes('库扫描'))
  expect(scanBtn).toBeTruthy()
  await scanBtn!.trigger('click')
  await flushPromises()
  return wrapper
}

describe('AnimeListView admin controls', () => {
  beforeEach(async () => {
    window.localStorage.clear()
    vi.clearAllMocks()
    const { listAnimes, createAnime, scanAnime } = await mockedAnimeApi()
    asMock(listAnimes).mockResolvedValue({ items: [], total: 0, page: 1, page_size: 20 })
    asMock(createAnime).mockResolvedValue(sampleAnime)
    asMock(scanAnime).mockResolvedValue({ scanned: 0, episodes: [] })
    await mockUnidentifiedPage([])
  })

  it('hides library-scan and add buttons for ordinary users', async () => {
    const wrapper = mountList(false)
    await flushPromises()
    expect(wrapper.text()).not.toContain('库扫描')
    expect(wrapper.text()).not.toContain('添加番剧')
    wrapper.unmount()
  })

  it('shows library-scan and add buttons for admins', async () => {
    const wrapper = mountList(true)
    await flushPromises()
    expect(wrapper.text()).toContain('库扫描')
    expect(wrapper.text()).toContain('添加番剧')
    wrapper.unmount()
  })
})

describe('AnimeListView scan polling', () => {
  beforeEach(async () => {
    window.localStorage.clear()
    vi.clearAllMocks()
    const { listAnimes, createAnime, scanAnime } = await mockedAnimeApi()
    asMock(listAnimes).mockResolvedValue({ items: [], total: 0, page: 1, page_size: 20 })
    asMock(createAnime).mockResolvedValue(sampleAnime)
    asMock(scanAnime).mockResolvedValue({ scanned: 0, episodes: [] })
    await mockUnidentifiedPage([])
  })

  it('renders unidentified only after GET scan returns done', async () => {
    const files = threeSiblingFiles()
    const { startLibraryScan, getLibraryScan, listUnidentified } = await mockedLibraryApi()
    asMock(startLibraryScan).mockResolvedValue({ state: 'running' })
    let resolveGet!: (job: ScanJob) => void
    asMock(getLibraryScan).mockReturnValue(
      new Promise((resolve) => {
        resolveGet = resolve
      }),
    )
    asMock(listUnidentified).mockResolvedValue({
      items: [],
      total: 0,
      page: 1,
      page_size: 100,
    })

    const wrapper = mountList(true)
    await flushPromises()
    await mockUnidentifiedPage(files)
    const scanBtn = wrapper.findAll('button').find((btn) => btn.text().includes('库扫描'))
    expect(scanBtn).toBeTruthy()
    await scanBtn!.trigger('click')
    await flushPromises()

    expect(startLibraryScan).toHaveBeenCalledTimes(1)
    expect(getLibraryScan).toHaveBeenCalledTimes(1)
    const callsWhileRunning = asMock(listUnidentified).mock.calls.length
    expect(wrapper.text()).not.toContain('ep01.mkv')

    resolveGet(doneJob(files))
    await flushPromises()

    expect(asMock(listUnidentified).mock.calls.length).toBeGreaterThan(callsWhileRunning)
    expect(wrapper.text()).toContain('ep01.mkv')
    expect(wrapper.text()).toContain('ep02.mkv')
    expect(wrapper.text()).toContain('ep03.mkv')
    expect(wrapper.text()).toContain('无法识别')
    wrapper.unmount()
  })

  it('loads persisted unidentified on admin enter without scanning', async () => {
    const files = threeSiblingFiles()
    await mockUnidentifiedPage(files)
    const wrapper = mountList(true)
    await flushPromises()
    expect(wrapper.text()).toContain('ep01.mkv')
    expect(wrapper.text()).toContain('无法识别文件')
    expect(wrapper.text()).toContain('（3）')
    wrapper.unmount()
  })
})

const confirmSuccess = {
  anime: sampleAnime,
  created: true,
  scanned: 3,
  episodes: [],
}

function cardFor(wrapper: ReturnType<typeof mountList>, fileName: string) {
  const card = wrapper.findAll('.inbox-card').find((item) => item.find('code').text() === fileName)
  expect(card).toBeTruthy()
  return card!
}

function rowFor(card: ReturnType<typeof cardFor>, label: string) {
  const row = card.findAll('.candidate-row').find((item) => item.text().includes(label))
  expect(row).toBeTruthy()
  return row!
}

function lastConfirmRequest(confirmInbox: unknown) {
  const calls = asMock(confirmInbox).mock.calls
  expect(calls.length).toBeGreaterThan(0)
  return calls[calls.length - 1][0]
}

describe('AnimeListView unidentified confirm', () => {
  beforeEach(async () => {
    window.localStorage.clear()
    vi.clearAllMocks()
    const { listAnimes, createAnime, scanAnime } = await mockedAnimeApi()
    asMock(listAnimes).mockResolvedValue({ items: [], total: 0, page: 1, page_size: 20 })
    asMock(createAnime).mockResolvedValue(sampleAnime)
    asMock(scanAnime).mockResolvedValue({ scanned: 3, episodes: [] })
    const { confirmInbox } = await mockedLibraryApi()
    asMock(confirmInbox).mockResolvedValue(confirmSuccess)
    await mockUnidentifiedPage([])
  })

  it('submits all same-dir files whose candidates contain the id via confirmInbox and dismisses them', async () => {
    const { listAnimes, createAnime, scanAnime } = await mockedAnimeApi()
    const { confirmInbox } = await mockedLibraryApi()
    const wrapper = await scanAsAdmin([
      ...threeSiblingFiles(),
      unidentifiedFile({
        file_name: 'other-dir.mkv',
        reason: 'ambiguous',
        file_path: 'OtherDir',
        candidates: sharedCandidates,
      }),
      unidentifiedFile({
        file_name: 'unrelated.mkv',
        reason: 'ambiguous',
        file_path: 'ShowDir',
        candidates: [{ id: 555, name: 'Unrelated', name_cn: '无关', score: 0.6 }],
      }),
    ])

    const row = rowFor(cardFor(wrapper, 'ep01.mkv'), '候选番剧')
    const batchBtn = row.find('.candidate-btn')
    expect(batchBtn.text()).toBe('归入此番剧（同目录 3 个文件）')

    const callsBeforeConfirm = asMock(listAnimes).mock.calls.length
    await batchBtn.trigger('click')
    await flushPromises()

    expect(confirmInbox).toHaveBeenCalledTimes(1)
    expect(confirmInbox).toHaveBeenCalledWith({
      bangumi_id: 101,
      file_path: 'ShowDir',
      file_names: ['ep01.mkv', 'ep02.mkv', 'ep03.mkv'],
    })
    expect(createAnime).not.toHaveBeenCalled()
    expect(scanAnime).not.toHaveBeenCalled()
    expect(wrapper.text()).not.toContain('ep01.mkv')
    expect(wrapper.text()).not.toContain('ep02.mkv')
    expect(wrapper.text()).not.toContain('ep03.mkv')
    expect(wrapper.text()).toContain('other-dir.mkv')
    expect(wrapper.text()).toContain('unrelated.mkv')
    expect(asMock(listAnimes).mock.calls.length).toBeGreaterThan(callsBeforeConfirm)
    wrapper.unmount()
  })

  it('"仅此文件" submits only the clicked file and keeps its siblings', async () => {
    const { confirmInbox } = await mockedLibraryApi()
    const wrapper = await scanAsAdmin(threeSiblingFiles())

    const row = rowFor(cardFor(wrapper, 'ep02.mkv'), '候选番剧')
    const singleBtn = row.find('.candidate-single-btn')
    expect(singleBtn.text()).toBe('仅此文件')
    await singleBtn.trigger('click')
    await flushPromises()

    expect(confirmInbox).toHaveBeenCalledWith({
      bangumi_id: 101,
      file_path: 'ShowDir',
      file_names: ['ep02.mkv'],
    })
    expect(wrapper.text()).not.toContain('ep02.mkv')
    expect(wrapper.text()).toContain('ep01.mkv')
    expect(wrapper.text()).toContain('ep03.mkv')
    wrapper.unmount()
  })

  it('renders confirm failure inline in the clicked card and never falls back to createAnime/scanAnime', async () => {
    const { createAnime, scanAnime } = await mockedAnimeApi()
    const { confirmInbox, ConfirmInboxError } = await mockedLibraryApi()
    asMock(confirmInbox).mockRejectedValue(
      new ConfirmInboxError(9999, 'review_required', '匹配需要人工确认: 全新目标没有可关联的文件'),
    )
    const wrapper = await scanAsAdmin(threeSiblingFiles())

    const card = cardFor(wrapper, 'ep01.mkv')
    await rowFor(card, '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()

    const inline = cardFor(wrapper, 'ep01.mkv').find('.inbox-card-error')
    expect(inline.exists()).toBe(true)
    expect(inline.text()).toContain('匹配需要人工确认: 全新目标没有可关联的文件')
    expect(cardFor(wrapper, 'ep02.mkv').find('.inbox-card-error').exists()).toBe(false)
    expect(cardFor(wrapper, 'ep03.mkv').find('.inbox-card-error').exists()).toBe(false)
    // 页面底部的 scanError 不再承载确认错误。
    expect(wrapper.findAll('p.error-msg')).toHaveLength(0)
    expect(createAnime).not.toHaveBeenCalled()
    expect(scanAnime).not.toHaveBeenCalled()
    expect(wrapper.text()).toContain('ep01.mkv')
    expect(wrapper.text()).toContain('ep02.mkv')
    expect(wrapper.text()).toContain('ep03.mkv')
    // review_required 后展开偏移输入与手动搜索入口。
    expect(cardFor(wrapper, 'ep01.mkv').find('.offset-input').exists()).toBe(true)
    expect(cardFor(wrapper, 'ep01.mkv').find('.search-toggle-btn').text()).toBe('手动搜索条目')
    wrapper.unmount()
  })

  it('shows no_match missing file names inline', async () => {
    const { confirmInbox, ConfirmInboxError } = await mockedLibraryApi()
    asMock(confirmInbox).mockRejectedValue(
      new ConfirmInboxError(9999, 'no_match', '这些文件未能归入该条目：ep03.mkv', ['ep03.mkv']),
    )
    const wrapper = await scanAsAdmin(threeSiblingFiles())

    await rowFor(cardFor(wrapper, 'ep01.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()

    const inline = cardFor(wrapper, 'ep01.mkv').find('.inbox-card-error')
    expect(inline.text()).toContain('这些文件未能归入该条目：ep03.mkv')
    expect(inline.findAll('.inbox-card-error-files li').map((li) => li.text())).toEqual(['ep03.mkv'])
    // no_match 不自动展开偏移输入。
    expect(cardFor(wrapper, 'ep01.mkv').find('.offset-input').exists()).toBe(false)
    expect(wrapper.text()).toContain('ep03.mkv')
    wrapper.unmount()
  })

  it('renders non-confirm errors (e.g. ApiError) inline as well', async () => {
    const { confirmInbox } = await mockedLibraryApi()
    asMock(confirmInbox).mockRejectedValue(new ApiError(-1, '响应格式错误：未返回有效的 ApiResponse'))
    const wrapper = await scanAsAdmin(threeSiblingFiles())

    await rowFor(cardFor(wrapper, 'ep02.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()

    expect(cardFor(wrapper, 'ep02.mkv').find('.inbox-card-error').text()).toContain('响应格式错误')
    expect(wrapper.findAll('p.error-msg')).toHaveLength(0)
    wrapper.unmount()
  })

  it('passes the episode offset after a review_required failure', async () => {
    const { confirmInbox, ConfirmInboxError } = await mockedLibraryApi()
    asMock(confirmInbox).mockRejectedValueOnce(
      new ConfirmInboxError(9999, 'review_required', '匹配需要人工确认: 章节冲突'),
    )
    const wrapper = await scanAsAdmin(threeSiblingFiles())

    await rowFor(cardFor(wrapper, 'ep01.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()
    expect(lastConfirmRequest(confirmInbox)).not.toHaveProperty('episode_offset')

    await cardFor(wrapper, 'ep01.mkv').find('.offset-input').setValue('77')
    await rowFor(cardFor(wrapper, 'ep01.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()

    expect(confirmInbox).toHaveBeenCalledTimes(2)
    expect(lastConfirmRequest(confirmInbox)).toEqual({
      bangumi_id: 101,
      file_path: 'ShowDir',
      file_names: ['ep01.mkv', 'ep02.mkv', 'ep03.mkv'],
      episode_offset: 77,
    })
    expect(wrapper.text()).not.toContain('ep01.mkv')
    wrapper.unmount()
  })

  it('confirms a manually searched Bangumi subject', async () => {
    const { confirmInbox } = await mockedLibraryApi()
    const { searchBangumi } = await mockedBangumiApi()
    asMock(searchBangumi).mockResolvedValue([
      { id: 633836, name: 'Re:Zero 4th', name_cn: '从零开始的异世界生活 第四季', summary: '', eps_count: 8, cover: '' },
    ])
    const wrapper = await scanAsAdmin([
      unidentifiedFile({
        file_name: 'rezero-19.mp4',
        reason: 'no match',
        file_path: 'Re0/Season4',
        candidates: [],
      }),
      unidentifiedFile({
        file_name: 'rezero-20.mp4',
        reason: 'no match',
        file_path: 'Re0/Season4',
        candidates: [],
      }),
    ])

    const card = cardFor(wrapper, 'rezero-19.mp4')
    await card.find('.search-toggle-btn').trigger('click')
    await card.find('.manual-search-input').setValue('Re Zero')
    await card.find('.manual-search-form').trigger('submit')
    await flushPromises()

    expect(searchBangumi).toHaveBeenCalledWith('Re Zero')
    const result = cardFor(wrapper, 'rezero-19.mp4').find('.manual-result-row')
    expect(result.text()).toContain('从零开始的异世界生活 第四季')
    expect(result.text()).toContain('8话')
    // 搜索结果不在任何候选里：默认批量只含本文件。
    expect(result.find('.manual-pick-btn').text()).toBe('归入此番剧（同目录 1 个文件）')
    await result.find('.manual-pick-btn').trigger('click')
    await flushPromises()

    expect(confirmInbox).toHaveBeenCalledWith({
      bangumi_id: 633836,
      file_path: 'Re0/Season4',
      file_names: ['rezero-19.mp4'],
    })
    expect(wrapper.text()).not.toContain('rezero-19.mp4')
    expect(wrapper.text()).toContain('rezero-20.mp4')
    wrapper.unmount()
  })

  it('shows candidate year / ep_count and degrades when the fields are missing', async () => {
    const wrapper = await scanAsAdmin([
      unidentifiedFile({
        file_name: 'meta.mkv',
        reason: 'ambiguous',
        file_path: 'MetaDir',
        candidates: [
          { id: 547888, name: 'Re:Zero 3rd', name_cn: '丧失篇', score: 1, year: 2024, ep_count: 16 },
          { id: 633836, name: 'Re:Zero 4th', name_cn: '夺还篇', score: 1 },
          { id: 9, name: 'Legacy', name_cn: '', score: 0.5, year: 0, ep_count: 0 },
        ],
      }),
    ])

    const card = cardFor(wrapper, 'meta.mkv')
    expect(rowFor(card, '丧失篇').find('.candidate-meta').text()).toBe('2024年 · 16话')
    expect(rowFor(card, '夺还篇').find('.candidate-meta').exists()).toBe(false)
    expect(rowFor(card, 'Legacy').find('.candidate-meta').exists()).toBe(false)
    expect(card.text()).not.toContain('undefined')
    expect(card.text()).not.toContain('0话')
    expect(rowFor(card, '夺还篇').text()).toContain('1.00')
    wrapper.unmount()
  })

  it('does not show pick buttons when candidates is empty but keeps manual search', async () => {
    const wrapper = await scanAsAdmin([
      unidentifiedFile({
        file_name: 'lonely.mkv',
        reason: 'no match',
        file_path: 'EmptyDir',
        candidates: [],
      }),
    ])

    expect(wrapper.text()).toContain('lonely.mkv')
    expect(wrapper.text()).toContain('no match')
    expect(wrapper.findAll('.candidate-btn')).toHaveLength(0)
    expect(cardFor(wrapper, 'lonely.mkv').find('.search-toggle-btn').exists()).toBe(true)
    wrapper.unmount()
  })

  it('passes empty file_path through to confirmInbox', async () => {
    const { confirmInbox } = await mockedLibraryApi()
    const wrapper = await scanAsAdmin([
      unidentifiedFile({
        file_name: 'root.mkv',
        reason: 'ambiguous',
        file_path: '',
        candidates: [{ id: 7, name: 'Root Show', name_cn: '根目录番', score: 0.88 }],
      }),
    ])

    await rowFor(cardFor(wrapper, 'root.mkv'), '根目录番').find('.candidate-btn').trigger('click')
    await flushPromises()

    expect(confirmInbox).toHaveBeenCalledWith({ bangumi_id: 7, file_path: '', file_names: ['root.mkv'] })
    expect(wrapper.text()).not.toContain('root.mkv')
    wrapper.unmount()
  })

  it('disables sibling candidate buttons for the same file_path while confirm is in flight', async () => {
    const { confirmInbox } = await mockedLibraryApi()
    let resolveConfirm!: (value: typeof confirmSuccess) => void
    asMock(confirmInbox).mockReturnValue(
      new Promise((resolve) => {
        resolveConfirm = resolve
      }),
    )
    const wrapper = await scanAsAdmin(threeSiblingFiles())

    await rowFor(cardFor(wrapper, 'ep01.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()

    const buttons = [...wrapper.findAll('.candidate-btn'), ...wrapper.findAll('.candidate-single-btn')]
    expect(buttons.length).toBeGreaterThan(1)
    expect(buttons.every((btn) => btn.attributes('disabled') !== undefined)).toBe(true)
    // 再次点击不会发起第二个请求。
    await rowFor(cardFor(wrapper, 'ep02.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    expect(confirmInbox).toHaveBeenCalledTimes(1)

    resolveConfirm(confirmSuccess)
    await flushPromises()
    wrapper.unmount()
  })
})

function pagedFiles(prefix: string, count: number, start = 1): UnidentifiedFile[] {
  return Array.from({ length: count }, (_, index) =>
    unidentifiedFile({
      file_name: `${prefix}${String(start + index).padStart(3, '0')}.mkv`,
      reason: 'ambiguous',
      file_path: 'BigDir',
      candidates: sharedCandidates,
    }),
  )
}

// 按 page 参数返回对应分页，total 为全量条数。
async function mockUnidentifiedPages(pages: UnidentifiedFile[][], total: number) {
  const { listUnidentified } = await mockedLibraryApi()
  asMock(listUnidentified).mockImplementation(async (page: number, pageSize: number) => ({
    items: pages[page - 1] ?? [],
    total,
    page,
    page_size: pageSize,
  }))
}

describe('AnimeListView inbox pagination', () => {
  beforeEach(async () => {
    window.localStorage.clear()
    vi.clearAllMocks()
    const { listAnimes } = await mockedAnimeApi()
    asMock(listAnimes).mockResolvedValue({ items: [], total: 0, page: 1, page_size: 20 })
    const { confirmInbox } = await mockedLibraryApi()
    asMock(confirmInbox).mockResolvedValue(confirmSuccess)
  })

  it('pulls every page sequentially until all items (>100) are loaded', async () => {
    const { listUnidentified } = await mockedLibraryApi()
    await mockUnidentifiedPages([pagedFiles('ep', 100, 1), pagedFiles('ep', 50, 101)], 150)

    const wrapper = mountList(true)
    await flushPromises()

    expect(asMock(listUnidentified).mock.calls).toEqual([
      [1, 100],
      [2, 100],
    ])
    expect(wrapper.findAll('.inbox-card')).toHaveLength(150)
    expect(wrapper.text()).toContain('ep001.mkv')
    expect(wrapper.text()).toContain('ep150.mkv')
    expect(wrapper.text()).toContain('无法识别文件（150）')
    wrapper.unmount()
  })

  it('stops when a page comes back empty even if total says there is more', async () => {
    const { listUnidentified } = await mockedLibraryApi()
    await mockUnidentifiedPages([pagedFiles('ep', 100, 1)], 180)

    const wrapper = mountList(true)
    await flushPromises()

    expect(listUnidentified).toHaveBeenCalledTimes(2)
    expect(wrapper.findAll('.inbox-card')).toHaveLength(100)
    wrapper.unmount()
  })

  it('batches same-dir siblings across pages and subtracts them from the total locally', async () => {
    const { confirmInbox, listUnidentified } = await mockedLibraryApi()
    const otherDir = unidentifiedFile({
      file_name: 'keep.mkv',
      reason: 'ambiguous',
      file_path: 'OtherDir',
      candidates: sharedCandidates,
    })
    await mockUnidentifiedPages([pagedFiles('ep', 100, 1), [...pagedFiles('ep', 2, 101), otherDir]], 103)

    const wrapper = mountList(true)
    await flushPromises()

    const batchBtn = rowFor(cardFor(wrapper, 'ep001.mkv'), '候选番剧').find('.candidate-btn')
    expect(batchBtn.text()).toBe('归入此番剧（同目录 102 个文件）')
    const callsBeforeConfirm = asMock(listUnidentified).mock.calls.length
    await batchBtn.trigger('click')
    await flushPromises()

    const req = lastConfirmRequest(confirmInbox)
    expect(req.bangumi_id).toBe(101)
    expect(req.file_path).toBe('BigDir')
    expect(req.file_names).toHaveLength(102)
    expect(req.file_names).toContain('ep101.mkv')
    expect(req.file_names).toContain('ep102.mkv')
    expect(req.file_names).not.toContain('keep.mkv')
    // 确认后从本地数组精确扣除，不重新拉取收件箱。
    expect(asMock(listUnidentified).mock.calls.length).toBe(callsBeforeConfirm)
    expect(wrapper.findAll('.inbox-card')).toHaveLength(1)
    expect(wrapper.text()).toContain('keep.mkv')
    expect(wrapper.text()).toContain('无法识别文件（1）')
    wrapper.unmount()
  })

  it('keeps the inbox empty and shows an error when a later page fails', async () => {
    const { listUnidentified } = await mockedLibraryApi()
    asMock(listUnidentified)
      .mockResolvedValueOnce({ items: pagedFiles('ep', 100, 1), total: 150, page: 1, page_size: 100 })
      .mockRejectedValueOnce(new ApiError(9999, '收件箱第二页加载失败'))

    const wrapper = mountList(true)
    await flushPromises()

    expect(listUnidentified).toHaveBeenCalledTimes(2)
    expect(wrapper.findAll('.inbox-card')).toHaveLength(0)
    expect(wrapper.text()).not.toContain('ep001.mkv')
    expect(wrapper.find('p.error-msg').text()).toContain('收件箱第二页加载失败')
    wrapper.unmount()
  })

  it('stops after maxPages (50) even if the server keeps reporting more items', async () => {
    const { listUnidentified } = await mockedLibraryApi()
    asMock(listUnidentified).mockImplementation(async (page: number, pageSize: number) => ({
      items: pagedFiles('p', 1, page),
      total: 100_000,
      page,
      page_size: pageSize,
    }))

    const wrapper = mountList(true)
    await flushPromises()

    expect(listUnidentified).toHaveBeenCalledTimes(50)
    expect(asMock(listUnidentified).mock.calls[49]).toEqual([50, 100])
    expect(wrapper.findAll('.inbox-card')).toHaveLength(50)
    wrapper.unmount()
  })
})

function deferred<T>() {
  let resolve!: (value: T) => void
  let reject!: (reason: unknown) => void
  const promise = new Promise<T>((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

function inboxPage(items: UnidentifiedFile[], total: number, page = 1) {
  return { items, total, page, page_size: 100 }
}

describe('FWI inboxIndex 候选索引', () => {
  it('契约例子：同目录 A 候选 [1]、B 候选 [1,2]，对 A 手选 2 → [A,B]，计数 2', () => {
    const a = unidentifiedFile({ file_name: 'A', reason: 'r', file_path: 'D', candidates: [{ id: 1, name: '1', name_cn: '', score: 1 }] })
    const b = unidentifiedFile({
      file_name: 'B',
      reason: 'r',
      file_path: 'D',
      candidates: [
        { id: 1, name: '1', name_cn: '', score: 1 },
        { id: 2, name: '2', name_cn: '', score: 1 },
      ],
    })
    const index = buildInboxIndex([a, b])
    expect(siblingNames(index, a, 2)).toEqual(['A', 'B'])
    expect(siblingCount(index, a, 2)).toBe(2)
    expect(siblingNames(index, a, 1)).toEqual(['A', 'B'])
    expect(siblingCount(index, a, 1)).toBe(2)
    expect(siblingNames(index, b, 2)).toEqual(['B'])
    expect(siblingCount(index, b, 2)).toBe(1)
  })

  it('目录键按 / 统一分隔符，空目录（根目录）是独立有效键', () => {
    const cand = [{ id: 7, name: 'R', name_cn: '', score: 1 }]
    const files = [
      unidentifiedFile({ file_name: 'w.mkv', reason: 'r', file_path: 'Show\\S1', candidates: cand }),
      unidentifiedFile({ file_name: 'u.mkv', reason: 'r', file_path: 'Show/S1', candidates: cand }),
      unidentifiedFile({ file_name: 'root1.mkv', reason: 'r', file_path: '', candidates: cand }),
      unidentifiedFile({ file_name: 'root2.mkv', reason: 'r', file_path: '', candidates: cand }),
      unidentifiedFile({ file_name: 'sub.mkv', reason: 'r', file_path: 'Sub', candidates: cand }),
    ]
    const index = buildInboxIndex(files)
    expect(siblingNames(index, files[1], 7)).toEqual(['w.mkv', 'u.mkv'])
    expect(siblingNames(index, files[2], 7)).toEqual(['root1.mkv', 'root2.mkv'])
    expect(siblingCount(index, files[3], 7)).toBe(2)
    expect(siblingNames(index, files[4], 7)).toEqual(['sub.mkv'])
  })

  it('精确文件名去重、按首次出现顺序，无候选文件手选时只含自身', () => {
    const cand = [{ id: 5, name: 'X', name_cn: '', score: 1 }]
    const files = [
      unidentifiedFile({ file_name: 'b.mkv', reason: 'r', file_path: 'D', candidates: cand }),
      unidentifiedFile({ file_name: 'a.mkv', reason: 'r', file_path: 'D', candidates: [...cand, ...cand] }),
      unidentifiedFile({ file_name: 'b.mkv', reason: 'other', file_path: 'D', candidates: cand }),
      unidentifiedFile({ file_name: 'B.mkv', reason: 'r', file_path: 'D', candidates: cand }),
      unidentifiedFile({ file_name: 'none.mkv', reason: 'r', file_path: 'D', candidates: [] }),
    ]
    const index = buildInboxIndex(files)
    expect(siblingNames(index, files[0], 5)).toEqual(['b.mkv', 'a.mkv', 'B.mkv'])
    expect(siblingCount(index, files[0], 5)).toBe(3)
    expect(siblingNames(index, files[4], 5)).toEqual(['none.mkv', 'b.mkv', 'a.mkv', 'B.mkv'])
    expect(siblingCount(index, files[4], 5)).toBe(4)
    expect(siblingNames(index, files[4], 404)).toEqual(['none.mkv'])
    expect(siblingCount(index, files[4], 404)).toBe(1)
    expect(siblingNames(buildInboxIndex([]), files[0], 5)).toEqual(['b.mkv'])
  })
})

describe('FWI 收件箱分页快照与并发确认', () => {
  beforeEach(async () => {
    window.localStorage.clear()
    vi.clearAllMocks()
    const { listAnimes } = await mockedAnimeApi()
    asMock(listAnimes).mockResolvedValue({ items: [], total: 0, page: 1, page_size: 20 })
    const { confirmInbox } = await mockedLibraryApi()
    asMock(confirmInbox).mockResolvedValue(confirmSuccess)
  })

  it('跨页：第二页文件的批量集合包含第一页同目录文件', async () => {
    const { confirmInbox } = await mockedLibraryApi()
    await mockUnidentifiedPages([pagedFiles('ep', 100, 1), pagedFiles('ep', 5, 101)], 105)
    const wrapper = mountList(true)
    await flushPromises()

    expect(wrapper.find('.inbox-incomplete').exists()).toBe(false)
    const batchBtn = rowFor(cardFor(wrapper, 'ep103.mkv'), '候选番剧').find('.candidate-btn')
    expect(batchBtn.text()).toBe('归入此番剧（同目录 105 个文件）')
    await batchBtn.trigger('click')
    await flushPromises()
    const req = lastConfirmRequest(confirmInbox)
    expect(req.file_names).toHaveLength(105)
    expect(req.file_names[0]).toBe('ep001.mkv')
    expect(req.file_names[104]).toBe('ep105.mkv')
    expect(wrapper.findAll('.inbox-card')).toHaveLength(0)
    wrapper.unmount()
  })

  it('根目录：空 file_path 的文件按同目录批量提交，不混入子目录', async () => {
    const { confirmInbox } = await mockedLibraryApi()
    const cand = [{ id: 7, name: 'Root Show', name_cn: '根目录番', score: 0.88 }]
    await mockUnidentifiedPage([
      unidentifiedFile({ file_name: 'root1.mkv', reason: 'ambiguous', file_path: '', candidates: cand }),
      unidentifiedFile({ file_name: 'root2.mkv', reason: 'ambiguous', file_path: '', candidates: cand }),
      unidentifiedFile({ file_name: 'sub.mkv', reason: 'ambiguous', file_path: 'Sub', candidates: cand }),
    ])
    const wrapper = mountList(true)
    await flushPromises()

    const batchBtn = rowFor(cardFor(wrapper, 'root2.mkv'), '根目录番').find('.candidate-btn')
    expect(batchBtn.text()).toBe('归入此番剧（同目录 2 个文件）')
    await batchBtn.trigger('click')
    await flushPromises()
    expect(confirmInbox).toHaveBeenCalledWith({ bangumi_id: 7, file_path: '', file_names: ['root1.mkv', 'root2.mkv'] })
    expect(wrapper.text()).not.toContain('root1.mkv')
    expect(wrapper.text()).toContain('sub.mkv')
    expect(wrapper.text()).toContain('无法识别文件（1）')
    wrapper.unmount()
  })

  it('多候选：每个候选按各自的同目录集合计数与提交', async () => {
    const { confirmInbox } = await mockedLibraryApi()
    const c101 = { id: 101, name: 'Show', name_cn: '甲番', score: 0.9 }
    const c102 = { id: 102, name: 'Other', name_cn: '乙番', score: 0.5 }
    await mockUnidentifiedPage([
      unidentifiedFile({ file_name: 'a.mkv', reason: 'ambiguous', file_path: 'M', candidates: [c101, c102] }),
      unidentifiedFile({ file_name: 'b.mkv', reason: 'ambiguous', file_path: 'M', candidates: [c101] }),
      unidentifiedFile({ file_name: 'c.mkv', reason: 'ambiguous', file_path: 'M', candidates: [c102] }),
      unidentifiedFile({ file_name: 'd.mkv', reason: 'ambiguous', file_path: 'M', candidates: [c101] }),
    ])
    const wrapper = mountList(true)
    await flushPromises()

    const card = cardFor(wrapper, 'a.mkv')
    expect(rowFor(card, '甲番').find('.candidate-btn').text()).toBe('归入此番剧（同目录 3 个文件）')
    expect(rowFor(card, '乙番').find('.candidate-btn').text()).toBe('归入此番剧（同目录 2 个文件）')
    await rowFor(card, '乙番').find('.candidate-btn').trigger('click')
    await flushPromises()
    expect(confirmInbox).toHaveBeenCalledWith({ bangumi_id: 102, file_path: 'M', file_names: ['a.mkv', 'c.mkv'] })
    expect(wrapper.text()).toContain('b.mkv')
    expect(wrapper.text()).toContain('d.mkv')
    // 删除后索引随列表重建：b 的甲番集合只剩 b、d。
    expect(rowFor(cardFor(wrapper, 'b.mkv'), '甲番').find('.candidate-btn').text()).toBe('归入此番剧（同目录 2 个文件）')
    wrapper.unmount()
  })

  it('无候选手选：手动搜索的 ID 不在本文件候选中时把自身放首位一次', async () => {
    const { confirmInbox } = await mockedLibraryApi()
    const { searchBangumi } = await mockedBangumiApi()
    asMock(searchBangumi).mockResolvedValue([{ id: 2, name: 'Two', name_cn: '二号', summary: '', eps_count: 0, cover: '' }])
    await mockUnidentifiedPage([
      unidentifiedFile({ file_name: 'A.mkv', reason: 'r', file_path: 'D', candidates: [{ id: 1, name: 'One', name_cn: '一号', score: 1 }] }),
      unidentifiedFile({
        file_name: 'B.mkv',
        reason: 'r',
        file_path: 'D',
        candidates: [
          { id: 1, name: 'One', name_cn: '一号', score: 1 },
          { id: 2, name: 'Two', name_cn: '二号', score: 1 },
        ],
      }),
    ])
    const wrapper = mountList(true)
    await flushPromises()

    const card = cardFor(wrapper, 'A.mkv')
    await card.find('.search-toggle-btn').trigger('click')
    await card.find('.manual-search-input').setValue('Two')
    await card.find('.manual-search-form').trigger('submit')
    await flushPromises()
    const pick = cardFor(wrapper, 'A.mkv').find('.manual-pick-btn')
    expect(pick.text()).toBe('归入此番剧（同目录 2 个文件）')
    await pick.trigger('click')
    await flushPromises()
    expect(confirmInbox).toHaveBeenCalledWith({ bangumi_id: 2, file_path: 'D', file_names: ['A.mkv', 'B.mkv'] })
    expect(wrapper.findAll('.inbox-card')).toHaveLength(0)
    wrapper.unmount()
  })

  it('空页提前结束：保留已拉取卡片并提示范围不全，批量被拒、仅此文件可提交', async () => {
    const { confirmInbox, listUnidentified } = await mockedLibraryApi()
    await mockUnidentifiedPages([pagedFiles('ep', 100, 1)], 180)
    const wrapper = mountList(true)
    await flushPromises()

    expect(listUnidentified).toHaveBeenCalledTimes(2)
    expect(wrapper.findAll('.inbox-card')).toHaveLength(100)
    expect(wrapper.find('.inbox-incomplete').text()).toContain('仅此文件')
    await rowFor(cardFor(wrapper, 'ep001.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()
    expect(confirmInbox).not.toHaveBeenCalled()
    expect(cardFor(wrapper, 'ep001.mkv').find('.inbox-card-error').text()).toContain('「仅此文件」')

    await rowFor(cardFor(wrapper, 'ep001.mkv'), '候选番剧').find('.candidate-single-btn').trigger('click')
    await flushPromises()
    expect(confirmInbox).toHaveBeenCalledTimes(1)
    expect(confirmInbox).toHaveBeenCalledWith({ bangumi_id: 101, file_path: 'BigDir', file_names: ['ep001.mkv'] })
    expect(wrapper.findAll('.inbox-card')).toHaveLength(99)
    expect(wrapper.text()).not.toContain('ep001.mkv')
    wrapper.unmount()
  })

  it('重复键：去重保留卡片并标记范围不全，禁止批量提交', async () => {
    const { confirmInbox, listUnidentified } = await mockedLibraryApi()
    const [a, b, c] = threeSiblingFiles()
    asMock(listUnidentified)
      .mockResolvedValueOnce(inboxPage([a, b], 3, 1))
      .mockResolvedValueOnce(inboxPage([{ ...b }, c], 3, 2))
    const wrapper = mountList(true)
    await flushPromises()

    expect(listUnidentified).toHaveBeenCalledTimes(2)
    expect(wrapper.findAll('.inbox-card')).toHaveLength(3)
    expect(wrapper.find('.inbox-incomplete').exists()).toBe(true)
    await rowFor(cardFor(wrapper, 'ep02.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()
    expect(confirmInbox).not.toHaveBeenCalled()
    expect(cardFor(wrapper, 'ep02.mkv').find('.inbox-card-error').text()).toContain('「仅此文件」')
    expect(cardFor(wrapper, 'ep01.mkv').find('.inbox-card-error').exists()).toBe(false)
    wrapper.unmount()
  })

  it('total 中途变化：保留已拉取的去重卡片、停止拉取并提示范围不全', async () => {
    const { confirmInbox, listUnidentified } = await mockedLibraryApi()
    const [a, b, c] = threeSiblingFiles()
    asMock(listUnidentified)
      .mockResolvedValueOnce(inboxPage([a, b], 5, 1))
      .mockResolvedValueOnce(inboxPage([c], 4, 2))
      .mockResolvedValue(inboxPage([], 4, 3))
    const wrapper = mountList(true)
    await flushPromises()

    expect(listUnidentified).toHaveBeenCalledTimes(2)
    expect(wrapper.findAll('.inbox-card')).toHaveLength(3)
    expect(wrapper.find('.inbox-incomplete').exists()).toBe(true)
    await rowFor(cardFor(wrapper, 'ep03.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()
    expect(confirmInbox).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('达到 50 页上限仍不完整：提示范围不全并拒绝批量', async () => {
    const { confirmInbox, listUnidentified } = await mockedLibraryApi()
    asMock(listUnidentified).mockImplementation(async (page: number, pageSize: number) => ({
      items: pagedFiles('p', 1, page),
      total: 100_000,
      page,
      page_size: pageSize,
    }))
    const wrapper = mountList(true)
    await flushPromises()

    expect(listUnidentified).toHaveBeenCalledTimes(50)
    expect(wrapper.findAll('.inbox-card')).toHaveLength(50)
    expect(wrapper.find('.inbox-incomplete').exists()).toBe(true)
    await rowFor(cardFor(wrapper, 'p001.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()
    expect(confirmInbox).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('解析失败：分页响应格式异常时清空整批卡片并报错', async () => {
    const { listUnidentified } = await mockedLibraryApi()
    asMock(listUnidentified)
      .mockResolvedValueOnce(inboxPage(pagedFiles('ep', 100, 1), 150, 1))
      .mockResolvedValueOnce({ items: null, total: 150, page: 2, page_size: 100 })
    const wrapper = mountList(true)
    await flushPromises()

    expect(wrapper.findAll('.inbox-card')).toHaveLength(0)
    expect(wrapper.find('.inbox-incomplete').exists()).toBe(false)
    expect(wrapper.find('p.error-msg').text()).toContain('未识别文件响应格式错误')
    wrapper.unmount()
  })

  it('加载序号作废旧响应：先发起的读取迟到时不覆盖新结果', async () => {
    const { listUnidentified, startLibraryScan, getLibraryScan } = await mockedLibraryApi()
    const first = deferred<ReturnType<typeof inboxPage>>()
    const fresh = unidentifiedFile({ file_name: 'fresh.mkv', reason: 'ambiguous', file_path: 'N', candidates: sharedCandidates })
    const stale = unidentifiedFile({ file_name: 'stale.mkv', reason: 'ambiguous', file_path: 'N', candidates: sharedCandidates })
    asMock(listUnidentified).mockReturnValueOnce(first.promise).mockResolvedValue(inboxPage([fresh], 1))
    asMock(startLibraryScan).mockResolvedValue({ state: 'running' })
    asMock(getLibraryScan).mockResolvedValue(doneJob([fresh]))
    const wrapper = mountList(true)
    await flushPromises()

    const scanBtn = wrapper.findAll('button').find((btn) => btn.text().includes('库扫描'))
    await scanBtn!.trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('fresh.mkv')

    first.resolve(inboxPage([stale], 1))
    await flushPromises()
    expect(wrapper.text()).toContain('fresh.mkv')
    expect(wrapper.text()).not.toContain('stale.mkv')
    wrapper.unmount()
  })

  it('提交成功令在途读失效：确认前发起的读取不得把已确认文件写回', async () => {
    const { listUnidentified, startLibraryScan, getLibraryScan, confirmInbox } = await mockedLibraryApi()
    const files = threeSiblingFiles()
    const inFlight = deferred<ReturnType<typeof inboxPage>>()
    asMock(listUnidentified).mockResolvedValueOnce(inboxPage(files, 3)).mockReturnValueOnce(inFlight.promise)
    asMock(startLibraryScan).mockResolvedValue({ state: 'running' })
    asMock(getLibraryScan).mockResolvedValue(doneJob(files))
    const wrapper = mountList(true)
    await flushPromises()

    const scanBtn = wrapper.findAll('button').find((btn) => btn.text().includes('库扫描'))
    await scanBtn!.trigger('click')
    await flushPromises()
    expect(listUnidentified).toHaveBeenCalledTimes(2)

    await rowFor(cardFor(wrapper, 'ep01.mkv'), '候选番剧').find('.candidate-single-btn').trigger('click')
    await flushPromises()
    expect(confirmInbox).toHaveBeenCalledTimes(1)
    expect(wrapper.text()).not.toContain('ep01.mkv')

    inFlight.resolve(inboxPage(files, 3))
    await flushPromises()
    expect(wrapper.text()).toContain('库扫描完成')
    expect(wrapper.text()).not.toContain('ep01.mkv')
    expect(wrapper.findAll('.inbox-card')).toHaveLength(2)
    expect(wrapper.text()).toContain('查看无法识别文件（2）')
    wrapper.unmount()
  })

  it('按目录门闩：不同目录并行确认，同目录在途复点无效，失败只提示当前卡片', async () => {
    const { confirmInbox, ConfirmInboxError } = await mockedLibraryApi()
    const dirA = deferred<typeof confirmSuccess>()
    const dirB = deferred<typeof confirmSuccess>()
    asMock(confirmInbox).mockImplementation((req: { file_path: string }) =>
      req.file_path === 'DirA' ? dirA.promise : dirB.promise,
    )
    await mockUnidentifiedPage([
      unidentifiedFile({ file_name: 'a1.mkv', reason: 'ambiguous', file_path: 'DirA', candidates: sharedCandidates }),
      unidentifiedFile({ file_name: 'a2.mkv', reason: 'ambiguous', file_path: 'DirA', candidates: sharedCandidates }),
      unidentifiedFile({ file_name: 'b1.mkv', reason: 'ambiguous', file_path: 'DirB', candidates: sharedCandidates }),
      unidentifiedFile({ file_name: 'b2.mkv', reason: 'ambiguous', file_path: 'DirB', candidates: sharedCandidates }),
    ])
    const wrapper = mountList(true)
    await flushPromises()

    await rowFor(cardFor(wrapper, 'a1.mkv'), '候选番剧').find('.candidate-single-btn').trigger('click')
    await flushPromises()
    expect(rowFor(cardFor(wrapper, 'a2.mkv'), '候选番剧').find('.candidate-btn').attributes('disabled')).toBeDefined()
    expect(rowFor(cardFor(wrapper, 'b1.mkv'), '候选番剧').find('.candidate-btn').attributes('disabled')).toBeUndefined()

    await rowFor(cardFor(wrapper, 'b1.mkv'), '候选番剧').find('.candidate-btn').trigger('click')
    await flushPromises()
    expect(confirmInbox).toHaveBeenCalledTimes(2)
    expect(lastConfirmRequest(confirmInbox)).toEqual({ bangumi_id: 101, file_path: 'DirB', file_names: ['b1.mkv', 'b2.mkv'] })

    // 同目录复点：门闩在途，组件层与视图层都不再发请求。
    const a2Card = wrapper.findAllComponents(InboxFileCard).find((item) => item.props('file').file_name === 'a2.mkv')
    expect(a2Card).toBeTruthy()
    a2Card!.vm.$emit('confirm', { bangumiId: 101, scope: 'single' })
    await flushPromises()
    expect(confirmInbox).toHaveBeenCalledTimes(2)

    dirB.resolve(confirmSuccess)
    await flushPromises()
    expect(wrapper.text()).not.toContain('b1.mkv')
    expect(wrapper.text()).not.toContain('b2.mkv')
    expect(rowFor(cardFor(wrapper, 'a2.mkv'), '候选番剧').find('.candidate-btn').attributes('disabled')).toBeDefined()

    dirA.reject(new ConfirmInboxError(9999, 'conflict', 'a1 冲突'))
    await flushPromises()
    expect(cardFor(wrapper, 'a1.mkv').find('.inbox-card-error').text()).toContain('a1 冲突')
    expect(cardFor(wrapper, 'a2.mkv').find('.inbox-card-error').exists()).toBe(false)
    expect(rowFor(cardFor(wrapper, 'a2.mkv'), '候选番剧').find('.candidate-btn').attributes('disabled')).toBeUndefined()
    expect(wrapper.text()).toContain('无法识别文件（2）')
    wrapper.unmount()
  })

  it('删除后索引失效：已确认文件移出集合，计数、卡片错误随之同步', async () => {
    const { confirmInbox, ConfirmInboxError } = await mockedLibraryApi()
    await mockUnidentifiedPage(threeSiblingFiles())
    const wrapper = mountList(true)
    await flushPromises()

    asMock(confirmInbox).mockRejectedValueOnce(new ConfirmInboxError(9999, 'upstream', '上游失败'))
    await rowFor(cardFor(wrapper, 'ep02.mkv'), '候选番剧').find('.candidate-single-btn').trigger('click')
    await flushPromises()
    expect(cardFor(wrapper, 'ep02.mkv').find('.inbox-card-error').exists()).toBe(true)

    await rowFor(cardFor(wrapper, 'ep02.mkv'), '候选番剧').find('.candidate-single-btn').trigger('click')
    await flushPromises()
    expect(wrapper.text()).not.toContain('ep02.mkv')
    expect(wrapper.findAll('.inbox-card-error')).toHaveLength(0)
    expect(wrapper.text()).toContain('无法识别文件（2）')

    const batchBtn = rowFor(cardFor(wrapper, 'ep01.mkv'), '候选番剧').find('.candidate-btn')
    expect(batchBtn.text()).toBe('归入此番剧（同目录 2 个文件）')
    await batchBtn.trigger('click')
    await flushPromises()
    expect(lastConfirmRequest(confirmInbox)).toEqual({ bangumi_id: 101, file_path: 'ShowDir', file_names: ['ep01.mkv', 'ep03.mkv'] })
    expect(wrapper.findAll('.inbox-card')).toHaveLength(0)
    wrapper.unmount()
  })
})
