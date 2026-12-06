import axios, { type AxiosResponse, type InternalAxiosRequestConfig } from 'axios'

export const TOKEN_STORAGE_KEY = 'fan_web_token'

export interface ApiResponse<T> {
  code: number
  message: string
  data: T
}

export class ApiError extends Error {
  readonly code: number

  constructor(code: number, message: string) {
    super(message)
    this.name = 'ApiError'
    this.code = code
  }
}

const api = axios.create({
  baseURL: '/api',
  timeout: 10_000,
})

api.interceptors.request.use((config: InternalAxiosRequestConfig) => {
  // 调用方显式提供 Authorization（如进度上报绑定的会话 token）时不覆盖。
  const token = localStorage.getItem(TOKEN_STORAGE_KEY)
  if (token && !config.headers.Authorization) {
    config.headers.Authorization = `Bearer ${token}`
  }
  return config
})

api.interceptors.response.use(
  (response) => {
    handleUnauthorized(response)
    return response
  },
  (error: unknown) => {
    if (axios.isAxiosError(error) && error.response) {
      if (error.response.status === 401 && isCurrentSessionRequest(error.config)) {
        clearStoredToken()
        redirectToLogin()
      }
      // 不打印完整响应体，避免登录/setup 等接口的敏感字段泄露到控制台或日志。
      console.error(`API 请求失败（${error.response.status}）`)
    }
    return Promise.reject(error)
  },
)

export function unwrap<T>(response: AxiosResponse<ApiResponse<T>>): T {
  const result = response.data as unknown
  // 后端在 200 下可能返回非 ApiResponse（如反代 502 页面、静态错误页），
  // 先校验结构，否则抛出更明确的“响应格式错误”，而非把整段 HTML 当错误信息。
  if (typeof result !== 'object' || result === null || !('code' in result)) {
    throw new ApiError(-1, '响应格式错误：未返回有效的 ApiResponse')
  }
  const apiResult = result as ApiResponse<T>
  if (apiResult.code !== 0) {
    throw new ApiError(apiResult.code, apiResult.message)
  }
  return apiResult.data
}

function handleUnauthorized(response: AxiosResponse<unknown>) {
  // 成功拦截器只处理 2xx 响应（401 不会进入这里，由错误拦截器处理），
  // 因此只需判断是否为“明确未认证”（code 2001）的响应。
  if (!isUnauthenticatedResponse(response.data)) {
    return
  }
  if (!isCurrentSessionRequest(response.config)) {
    return
  }
  clearStoredToken()
  redirectToLogin()
}

function isUnauthenticatedResponse(data: unknown): boolean {
  if (typeof data !== 'object' || data === null || !('code' in data)) {
    return false
  }
  return data.code === 2001
}

// 失败请求是否仍属于当前登录会话：请求拦截器在发送时把当时的 token 写进 Authorization，
// 因此比较它与现在存储的 token。换账号后，旧账号的请求迟到返回 401/2001，
// 只把错误交给调用方，不清除新账号的凭据、不跳登录页。
// 发送时无 token 的请求：此后若已有（新登录的）token，同样不属于当前会话；
// 仍无 token 时保持原行为。
function isCurrentSessionRequest(config: { headers?: unknown } | undefined): boolean {
  const headers = config?.headers as { Authorization?: unknown } | undefined
  const sent = typeof headers?.Authorization === 'string' ? headers.Authorization : undefined
  const stored = localStorage.getItem(TOKEN_STORAGE_KEY)
  const current = stored ? `Bearer ${stored}` : undefined
  return sent === current
}

function clearStoredToken() {
  localStorage.removeItem(TOKEN_STORAGE_KEY)
}

// 同一会话内的未认证跳转只触发一次，避免后台轮询/进度上报在 2001 时反复触发整页刷新。
let redirectedToLogin = false

function redirectToLogin() {
  if (redirectedToLogin) {
    return
  }
  // 已在登录页时不置位：否则带过期 token 打开 /login 触发一次 2001 就会把
  // 闩锁永久锁上，之后再遇到 2001 都不再跳转。
  if (window.location.pathname === '/login') {
    return
  }
  redirectedToLogin = true
  // 与路由守卫一致地携带 redirect 参数，登录后回到原页面。
  const redirect = window.location.pathname + window.location.search
  window.location.assign(`/login?redirect=${encodeURIComponent(redirect)}`)
}

// 登录成功后复位跳转闩锁。登录是 SPA 内跳转（auth.login + router.push），
// 不会发生整页刷新，因此必须由调用方显式复位，否则本次会话后续再收到
// 2001 时不会再跳转登录页，用户会卡在无响应的页面上。
export function resetLoginRedirect() {
  redirectedToLogin = false
}

export default api
