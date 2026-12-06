import type { AxiosAdapter, AxiosResponse, InternalAxiosRequestConfig } from 'axios'
import { AxiosError } from 'axios'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import api, { TOKEN_STORAGE_KEY } from './index'
import { reportProgress } from './progress'

// 用请求替身驱动真实的 axios 请求/响应拦截器：每个请求挂起到测试放行。
type Gate = {
  config: InternalAxiosRequestConfig
  respond: (status: number, body: unknown) => void
}

describe('api 401/2001 ownership', () => {
  const originalAdapter = api.defaults.adapter
  let gates: Gate[]

  beforeEach(() => {
    gates = []
    // 在 /login 页：登出跳转被既有逻辑跳过，便于只观察凭据是否被清除。
    window.history.pushState({}, '', '/login')
    const adapter: AxiosAdapter = (config) =>
      new Promise<AxiosResponse>((resolve, reject) => {
        gates.push({
          config: config as InternalAxiosRequestConfig,
          respond: (status, body) => {
            const response = { data: body, status, statusText: '', headers: {}, config } as AxiosResponse
            if (status >= 200 && status < 300) resolve(response)
            else reject(new AxiosError('failed', String(status), config, null, response))
          },
        })
      })
    api.defaults.adapter = adapter
    vi.spyOn(console, 'error').mockImplementation(() => undefined)
  })

  afterEach(() => {
    api.defaults.adapter = originalAdapter
    vi.restoreAllMocks()
  })

  const unauthenticated = { code: 2001, message: '登录状态已失效', data: null }

  async function flush() {
    for (let i = 0; i < 10; i += 1) await Promise.resolve()
  }

  it('business 2001 on the current session still clears the stored token', async () => {
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
    const request = api.post('/progress/3').catch(() => undefined)
    await flush()
    expect(gates[0].config.headers.Authorization).toBe('Bearer token-A')
    gates[0].respond(200, unauthenticated)
    await request
    expect(window.localStorage.getItem(TOKEN_STORAGE_KEY)).toBeNull()
  })

  it('HTTP 401 on the current session still clears the stored token', async () => {
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
    const request = api.post('/progress/3').catch(() => undefined)
    await flush()
    gates[0].respond(401, {})
    await request
    expect(window.localStorage.getItem(TOKEN_STORAGE_KEY)).toBeNull()
  })

  it('late business 2001 of account A does not clear the token of account B', async () => {
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
    const request = api.post('/progress/3').catch(() => undefined)
    await flush()
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
    gates[0].respond(200, unauthenticated)
    await request
    expect(window.localStorage.getItem(TOKEN_STORAGE_KEY)).toBe('token-B')
  })

  it('late HTTP 401 of account A does not clear the token of account B', async () => {
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
    const request = api.post('/progress/3').catch(() => undefined)
    await flush()
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
    gates[0].respond(401, {})
    await request
    expect(window.localStorage.getItem(TOKEN_STORAGE_KEY)).toBe('token-B')
  })

  it('late 2001 of a request sent without token does not clear a token stored afterwards', async () => {
    const request = api.get('/auth/me').catch(() => undefined)
    await flush()
    expect(gates[0].config.headers.Authorization).toBeUndefined()
    window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
    gates[0].respond(200, unauthenticated)
    await request
    expect(window.localStorage.getItem(TOKEN_STORAGE_KEY)).toBe('token-B')
  })

  it('2001 on a request sent without token and with no stored token keeps the existing behavior', async () => {
    window.history.pushState({}, '', '/watch/1/3')
    const assign = vi.fn()
    vi.stubGlobal('location', { ...window.location, pathname: '/watch/1/3', search: '', assign })
    const request = api.get('/auth/me').catch(() => undefined)
    await flush()
    gates[0].respond(200, unauthenticated)
    await request
    expect(assign).toHaveBeenCalledTimes(1)
    vi.unstubAllGlobals()
  })
  describe('explicit session token on progress reports', () => {
    it('sends the explicit token even though another account is stored', async () => {
      window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
      const request = reportProgress(3, 0, true, 'token-A').catch(() => undefined)
      await flush()
      expect(gates[0].config.headers.Authorization).toBe('Bearer token-A')
      gates[0].respond(200, { code: 0, message: 'ok', data: null })
      await request
    })

    it('keeps the explicit token when the stored credential changes right after the call', async () => {
      window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
      const request = reportProgress(3, 0, true, 'token-A').catch(() => undefined)
      // 调用返回后、请求拦截器真正读取凭据之前，另一标签页换成了账号 B
      window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
      await flush()
      expect(gates[0].config.headers.Authorization).toBe('Bearer token-A')
      gates[0].respond(200, { code: 0, message: 'ok', data: null })
      await request
    })

    it('still fills Authorization from the stored token when none is given', async () => {
      window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
      const request = reportProgress(3, 0, true).catch(() => undefined)
      await flush()
      expect(gates[0].config.headers.Authorization).toBe('Bearer token-B')
      gates[0].respond(200, { code: 0, message: 'ok', data: null })
      await request
    })

    it('does not overwrite an Authorization header provided by the caller', async () => {
      window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
      const request = api.get('/x', { headers: { Authorization: 'Bearer explicit' } }).catch(() => undefined)
      await flush()
      expect(gates[0].config.headers.Authorization).toBe('Bearer explicit')
      gates[0].respond(200, { code: 0, message: 'ok', data: null })
      await request
    })

    it('late 2001 of a request carrying an explicit old token does not clear the new account', async () => {
      window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
      const request = reportProgress(3, 0, true, 'token-A').catch(() => undefined)
      await flush()
      gates[0].respond(200, unauthenticated)
      await request
      expect(window.localStorage.getItem(TOKEN_STORAGE_KEY)).toBe('token-B')
    })

    it('late 401 of a request carrying an explicit old token does not clear the new account', async () => {
      window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-B')
      const request = reportProgress(3, 0, true, 'token-A').catch(() => undefined)
      await flush()
      gates[0].respond(401, {})
      await request
      expect(window.localStorage.getItem(TOKEN_STORAGE_KEY)).toBe('token-B')
    })

    it('2001 of a request whose explicit token is still the current session clears it', async () => {
      window.localStorage.setItem(TOKEN_STORAGE_KEY, 'token-A')
      const request = reportProgress(3, 0, true, 'token-A').catch(() => undefined)
      await flush()
      gates[0].respond(200, unauthenticated)
      await request
      expect(window.localStorage.getItem(TOKEN_STORAGE_KEY)).toBeNull()
    })
  })
})
