// 播放断点账本（契约 4.6 C6）：每个实例仅属一个加载会话，内部以 episodeId 索引，
// 保存待确认位置与写入版本；无网络副作用。
// FW_STAGE0：契约骨架，方法尚未实现，由 FW1 接管。

export type PlaybackStamp = {
  token: string | null
  episodeId: number
  seq: number
  position: number
  watched: boolean
}

export type ReadFence = { seq: number; pending: boolean }

export class PlaybackLedger {
  // 立即记录并分配递增序号。
  record(_token: string | null, _episodeId: number, _position: number, _watched: boolean): PlaybackStamp {
    throw new Error('FW_STAGE0: PlaybackLedger.record 尚未实现')
  }

  // 在 GET 进度前捕获读取栅栏。
  beginRead(_episodeId: number): ReadFence {
    throw new Error('FW_STAGE0: PlaybackLedger.beginRead 尚未实现')
  }

  // 仅对应序号可确认当前位置，失败保留。
  settle(_stamp: PlaybackStamp, _ok: boolean): void {
    throw new Error('FW_STAGE0: PlaybackLedger.settle 尚未实现')
  }

  // 按 5.5 选择断点；未登记返回 remote。
  resume(_episodeId: number, _fence: ReadFence, _remote: number): number {
    throw new Error('FW_STAGE0: PlaybackLedger.resume 尚未实现')
  }
}
