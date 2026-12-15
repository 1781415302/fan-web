import api, { type ApiResponse, TOKEN_STORAGE_KEY, unwrap } from './index'
import type { Anime, Episode, PaginatedAnimes, ScanResult } from '../types/anime'

export async function listAnimes(
  page: number,
  pageSize: number,
  keyword: string,
): Promise<PaginatedAnimes> {
  const response = await api.get<ApiResponse<PaginatedAnimes>>('/animes', {
    params: { page, page_size: pageSize, keyword: keyword || undefined },
  })
  return unwrap(response)
}

export async function getAnime(id: number): Promise<Anime> {
  const response = await api.get<ApiResponse<Anime>>(`/animes/${id}`)
  return unwrap(response)
}

export async function createAnime(bangumiId: number, filePath: string): Promise<Anime> {
  const response = await api.post<ApiResponse<Anime>>('/animes', {
    bangumi_id: bangumiId,
    file_path: filePath,
  })
  return unwrap(response)
}

export async function updateAnime(
  id: number,
  data: {
    title: string
    title_cn: string
    summary: string
    ep_count: number
    file_path: string
  },
): Promise<void> {
  const response = await api.put<ApiResponse<null>>(`/animes/${id}`, data)
  unwrap(response)
}

export async function deleteAnime(id: number): Promise<void> {
  const response = await api.delete<ApiResponse<null>>(`/animes/${id}`)
  unwrap(response)
}

// 单番扫描仍同步执行，可保留 600s 超时；全库扫描已改作业，不再走这条路径。
const SCAN_TIMEOUT_MS = 600_000

export async function scanAnime(id: number): Promise<ScanResult> {
  const response = await api.post<ApiResponse<ScanResult>>(`/animes/${id}/scan`, undefined, {
    timeout: SCAN_TIMEOUT_MS,
  })
  return unwrap(response)
}

export async function rebindAnime(id: number, bangumiId: number): Promise<Anime> {
  const response = await api.post<ApiResponse<Anime>>(`/animes/${id}/rebind`, {
    bangumi_id: bangumiId,
  })
  return unwrap(response)
}

// 管理员清理失效剧集（契约 4.1 C1）：预览只列磁盘上明确不存在的剧集行，删除须携带预览 revision 与全部 ID。
export type MissingItem = {
  episode_id: number
  ep_number: number
  file_name: string
  progress_count: number
  pending_count: number
}

export type MissingPreview = { anime_id: number; revision: string; items: MissingItem[] }

// 清理预览与清理请求绑定登录会话（与 progress.ts 的 reportProgress 相同的显式 token 方式，请求拦截器不会覆盖）：
// sessionToken 缺省时在调用当下同步取存储的 token。详情页在预览/确认时同步复核会话后立即调用，
// 因此请求携带的就是发起预览、确认清理的那个会话；之后另一标签页换号也不会被拦截器换成新账号的凭据。
function storedSessionToken() {
  return localStorage.getItem(TOKEN_STORAGE_KEY)
}

export async function previewMissing(
  id: number,
  sessionToken: string | null = storedSessionToken(),
): Promise<MissingPreview> {
  const url = `/admin/animes/${id}/missing`
  const response = sessionToken
    ? await api.get<ApiResponse<MissingPreview>>(url, { headers: { Authorization: `Bearer ${sessionToken}` } })
    : await api.get<ApiResponse<MissingPreview>>(url)
  return unwrap(response)
}

export async function deleteMissing(
  id: number,
  revision: string,
  episodeIds: number[],
  sessionToken: string | null = storedSessionToken(),
): Promise<{ deleted: number }> {
  const url = `/admin/animes/${id}/missing/cleanup`
  const body = { revision, episode_ids: episodeIds }
  const response = sessionToken
    ? await api.post<ApiResponse<{ deleted: number }>>(url, body, {
        headers: { Authorization: `Bearer ${sessionToken}` },
      })
    : await api.post<ApiResponse<{ deleted: number }>>(url, body)
  return unwrap(response)
}

export async function listEpisodes(animeId: number): Promise<Episode[]> {
  const response = await api.get<ApiResponse<Episode[]>>(`/animes/${animeId}/episodes`)
  return unwrap(response)
}
