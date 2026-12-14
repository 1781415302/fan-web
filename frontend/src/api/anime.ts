import api, { type ApiResponse, unwrap } from './index'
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

export async function previewMissing(id: number): Promise<MissingPreview> {
  const response = await api.get<ApiResponse<MissingPreview>>(`/admin/animes/${id}/missing`)
  return unwrap(response)
}

export async function deleteMissing(
  id: number,
  revision: string,
  episodeIds: number[],
): Promise<{ deleted: number }> {
  const response = await api.post<ApiResponse<{ deleted: number }>>(`/admin/animes/${id}/missing/cleanup`, {
    revision,
    episode_ids: episodeIds,
  })
  return unwrap(response)
}

export async function listEpisodes(animeId: number): Promise<Episode[]> {
  const response = await api.get<ApiResponse<Episode[]>>(`/animes/${animeId}/episodes`)
  return unwrap(response)
}
