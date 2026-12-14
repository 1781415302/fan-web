import { flushPromises, mount } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { ApiError } from '../api'
import UpdateView from './UpdateView.vue'

const mocks = vi.hoisted(() => ({
  checkUpdate: vi.fn(),
  performUpdate: vi.fn(),
}))

vi.mock('../api/update', () => ({
  checkUpdate: mocks.checkUpdate,
  performUpdate: mocks.performUpdate,
}))

function mountUpdate() {
  const pinia = createPinia()
  setActivePinia(pinia)
  return mount(UpdateView, {
    global: { plugins: [pinia] },
  })
}

describe('UpdateView stale_old', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.stubGlobal('confirm', vi.fn(() => true))
  })

  it('hides perform when stale_old is set', async () => {
    mocks.checkUpdate.mockResolvedValue({
      has_update: true,
      current_version: 'v1.3.0',
      latest_version: 'v1.3.1',
      release_notes: 'notes',
      stale_old: true,
    })
    const wrapper = mountUpdate()
    await wrapper.get('button').trigger('click')
    await flushPromises()

    expect(wrapper.text()).toContain('检测到更新残留备份')
    expect(wrapper.text()).not.toContain('立即更新')
    wrapper.unmount()
  })

  it('allows perform when there is an update and no stale backup', async () => {
    mocks.checkUpdate.mockResolvedValue({
      has_update: true,
      current_version: 'v1.3.0',
      latest_version: 'v1.3.1',
      release_notes: '',
      stale_old: false,
      download_size: 1024,
    })
    mocks.performUpdate.mockResolvedValue({ message: '更新完成', hint: '请稍候' })
    const wrapper = mountUpdate()
    await wrapper.get('button').trigger('click')
    await flushPromises()

    const perform = wrapper.findAll('button').find((button) => button.text().includes('立即更新'))
    expect(perform).toBeTruthy()
    await perform!.trigger('click')
    await flushPromises()
    expect(mocks.performUpdate).toHaveBeenCalledTimes(1)
    wrapper.unmount()
  })
})

function findPerform(wrapper: ReturnType<typeof mountUpdate>) {
  return wrapper.findAll('button').find((button) => button.text().includes('立即更新'))
}

async function checkWith(wrapper: ReturnType<typeof mountUpdate>) {
  await wrapper.get('button').trigger('click')
  await flushPromises()
}

const updateAvailable = {
  has_update: true,
  current_version: 'v1.5.4',
  latest_version: 'v1.5.5',
  release_notes: 'notes',
  stale_old: false,
  download_size: 2048,
}

describe('FWV 更新确认版本锁与检查异常展示', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.stubGlobal('confirm', vi.fn(() => true))
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it('FWV perform 传递用户确认的 latest_version', async () => {
    mocks.checkUpdate.mockResolvedValue({ ...updateAvailable })
    mocks.performUpdate.mockResolvedValue({ message: '更新完成，正在重启...', hint: '请稍候' })
    const wrapper = mountUpdate()
    await checkWith(wrapper)

    await findPerform(wrapper)!.trigger('click')
    await flushPromises()
    expect(window.confirm).toHaveBeenCalledWith(expect.stringContaining('v1.5.5'))
    expect(mocks.performUpdate).toHaveBeenCalledTimes(1)
    expect(mocks.performUpdate).toHaveBeenCalledWith('v1.5.5')
    expect(wrapper.text()).toContain('更新完成，正在重启...')
    wrapper.unmount()
  })

  it('FWV 取消确认时不发起更新', async () => {
    vi.stubGlobal('confirm', vi.fn(() => false))
    mocks.checkUpdate.mockResolvedValue({ ...updateAvailable })
    const wrapper = mountUpdate()
    await checkWith(wrapper)

    await findPerform(wrapper)!.trigger('click')
    await flushPromises()
    expect(mocks.performUpdate).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('FWV 检查后换版返回 1001 时清除旧结果，禁止按旧按钮重试，重新检查后确认新版本', async () => {
    mocks.checkUpdate.mockResolvedValueOnce({ ...updateAvailable })
    mocks.performUpdate.mockRejectedValueOnce(new ApiError(1001, '目标版本已变更，请重新检查更新'))
    const wrapper = mountUpdate()
    await checkWith(wrapper)

    await findPerform(wrapper)!.trigger('click')
    await flushPromises()
    expect(mocks.performUpdate).toHaveBeenCalledWith('v1.5.5')
    expect(wrapper.text()).toContain('目标版本已变更，请重新检查更新')
    expect(wrapper.text()).not.toContain('服务端可能仍在更新')
    expect(findPerform(wrapper)).toBeUndefined()
    expect(wrapper.text()).not.toContain('v1.5.5')

    mocks.checkUpdate.mockResolvedValueOnce({ ...updateAvailable, latest_version: 'v1.5.6' })
    mocks.performUpdate.mockResolvedValueOnce({ message: '更新完成，正在重启...', hint: '' })
    await checkWith(wrapper)
    await findPerform(wrapper)!.trigger('click')
    await flushPromises()
    expect(mocks.performUpdate).toHaveBeenCalledTimes(2)
    expect(mocks.performUpdate).toHaveBeenLastCalledWith('v1.5.6')
    wrapper.unmount()
  })

  it('FWV 已无候选（1001 已是最新版本）同样要求重新检查', async () => {
    mocks.checkUpdate.mockResolvedValue({ ...updateAvailable })
    mocks.performUpdate.mockRejectedValue(new ApiError(1001, '已是最新版本'))
    const wrapper = mountUpdate()
    await checkWith(wrapper)

    await findPerform(wrapper)!.trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('已是最新版本，请重新检查更新')
    expect(findPerform(wrapper)).toBeUndefined()
    wrapper.unmount()
  })

  it('FWV 其他更新失败保留按钮并提示服务端可能仍在更新', async () => {
    mocks.checkUpdate.mockResolvedValue({ ...updateAvailable })
    mocks.performUpdate.mockRejectedValue(new ApiError(9999, '下载失败'))
    const wrapper = mountUpdate()
    await checkWith(wrapper)

    await findPerform(wrapper)!.trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('下载失败，服务端可能仍在更新，请稍候')
    expect(findPerform(wrapper)).toBeTruthy()
    wrapper.unmount()
  })

  it('FWV 无本端发布时不渲染为已是最新', async () => {
    mocks.checkUpdate.mockResolvedValue({
      has_update: false,
      current_version: 'v1.5.4',
      latest_version: '',
      release_notes: '',
      stale_old: false,
    })
    const wrapper = mountUpdate()
    await checkWith(wrapper)

    expect(wrapper.text()).toContain('未找到本端发布')
    expect(wrapper.text()).toContain('未找到适用于本服务器平台的正式发布')
    expect(wrapper.text()).not.toContain('已是最新')
    expect(findPerform(wrapper)).toBeUndefined()
    wrapper.unmount()
  })

  it('FWV 相同版本时显示已是最新', async () => {
    mocks.checkUpdate.mockResolvedValue({
      has_update: false,
      current_version: 'v1.5.5',
      latest_version: 'v1.5.5',
      release_notes: '',
      stale_old: false,
    })
    const wrapper = mountUpdate()
    await checkWith(wrapper)

    expect(wrapper.text()).toContain('当前已是最新版本')
    expect(findPerform(wrapper)).toBeUndefined()
    wrapper.unmount()
  })

  it.each([
    ['限流/连接失败', '无法连接更新服务器'],
    ['检查范围不足', '检查范围不足：最近 300 条发布中未找到本端正式版'],
  ])('FWV Check 的 data.error（%s）按检查失败展示，不误报已最新', async (_label, message) => {
    mocks.checkUpdate.mockResolvedValue({
      has_update: false,
      current_version: 'v1.5.4',
      latest_version: '',
      release_notes: '',
      error: message,
      stale_old: false,
    })
    const wrapper = mountUpdate()
    await checkWith(wrapper)

    expect(wrapper.get('[role="alert"]').text()).toContain(message)
    expect(wrapper.text()).toContain('检查失败')
    expect(wrapper.text()).not.toContain('已是最新')
    expect(findPerform(wrapper)).toBeUndefined()
    wrapper.unmount()
  })

  it('FWV 检查请求失败时清除上一次的结果', async () => {
    mocks.checkUpdate.mockResolvedValueOnce({ ...updateAvailable })
    const wrapper = mountUpdate()
    await checkWith(wrapper)
    expect(findPerform(wrapper)).toBeTruthy()

    mocks.checkUpdate.mockRejectedValueOnce(new ApiError(2002, '权限不足'))
    await checkWith(wrapper)
    expect(wrapper.text()).toContain('权限不足')
    expect(findPerform(wrapper)).toBeUndefined()
    expect(wrapper.text()).not.toContain('v1.5.5')
    expect(mocks.performUpdate).not.toHaveBeenCalled()
    wrapper.unmount()
  })

  it('FWV 有更新但存在残留备份时不提示已是最新', async () => {
    mocks.checkUpdate.mockResolvedValue({ ...updateAvailable, stale_old: true })
    const wrapper = mountUpdate()
    await checkWith(wrapper)

    expect(wrapper.text()).toContain('检测到更新残留备份')
    expect(wrapper.text()).not.toContain('已是最新')
    expect(findPerform(wrapper)).toBeUndefined()
    wrapper.unmount()
  })
})

describe('FWV performUpdate 请求体与长超时', () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  async function loadActual() {
    const actualIndex = await vi.importActual<typeof import('../api/index')>('../api/index')
    const actualUpdate = await vi.importActual<typeof import('../api/update')>('../api/update')
    const post = vi.spyOn(actualIndex.default, 'post').mockResolvedValue({
      data: { code: 0, message: 'ok', data: { message: '更新完成，正在重启...', hint: 'h' } },
    })
    return { actualIndex, actualUpdate, post }
  }

  it('FWV 携带确认版本时发送 expected_version 并维持长超时', async () => {
    const { actualUpdate, post } = await loadActual()
    await expect(actualUpdate.performUpdate('v1.5.5')).resolves.toEqual({ message: '更新完成，正在重启...', hint: 'h' })
    expect(post).toHaveBeenCalledWith('/admin/update/perform', { expected_version: 'v1.5.5' }, { timeout: 300_000 })
  })

  it('FWV 省略版本时保持旧的空体请求', async () => {
    const { actualUpdate, post } = await loadActual()
    await actualUpdate.performUpdate()
    expect(post).toHaveBeenCalledWith('/admin/update/perform', undefined, { timeout: 300_000 })
  })

  it('FWV 服务端 1001 以 ApiError 抛出', async () => {
    const { actualIndex, actualUpdate, post } = await loadActual()
    post.mockResolvedValue({ data: { code: 1001, message: '目标版本已变更，请重新检查更新', data: null } })
    const err = await actualUpdate.performUpdate('v1.5.5').catch((e: unknown) => e)
    expect(err).toBeInstanceOf(actualIndex.ApiError)
    expect((err as InstanceType<typeof actualIndex.ApiError>).code).toBe(1001)
  })
})
