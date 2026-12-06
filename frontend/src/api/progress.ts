import api, { type ApiResponse, unwrap } from './index'
import type { AnimeProgress, EpisodeProgress } from '../types/progress'

export async function getProgress(episodeId: number): Promise<EpisodeProgress> {
  const response = await api.get<ApiResponse<EpisodeProgress>>(`/progress/${episodeId}`)
  return unwrap(response)
}

// sessionToken：调用方绑定的登录会话 token。传入时随请求显式携带（请求拦截器不会覆盖），
// 避免校验之后、请求真正发出之前凭据被换成别的账号；不传则沿用拦截器从 localStorage 取的当前 token。
export async function reportProgress(
  episodeId: number,
  position: number,
  watched: boolean,
  sessionToken?: string,
): Promise<void> {
  const response = await api.post<ApiResponse<null>>(
    `/progress/${episodeId}`,
    { position, watched },
    sessionToken ? { headers: { Authorization: `Bearer ${sessionToken}` } } : undefined,
  )
  unwrap(response)
}

export async function getAnimeProgress(animeId: number): Promise<AnimeProgress[]> {
  const response = await api.get<ApiResponse<AnimeProgress[]>>(`/progress/anime/${animeId}`)
  return unwrap(response)
}
