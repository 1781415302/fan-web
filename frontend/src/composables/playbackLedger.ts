// 播放断点账本（契约 4.6 C6）：每个实例仅属一个加载会话（登录会话），内部以 episodeId 索引，
// 保存待确认位置与写入版本；无网络副作用，纯内存，不抛错。
// 发送方在入队前 record 取得快照，请求结束后对「所捕获的实例」settle；
// 加载方在 GET 前 beginRead，响应返回后用 resume 选断点（GET 可能读到写入之前的旧库）。

export type PlaybackStamp = {
  token: string | null
  episodeId: number
  seq: number
  position: number
  watched: boolean
}

export type ReadFence = { seq: number; pending: boolean }

type LedgerEntry = {
  // 该集最近一次 record 的序号（含 position=0 的记录），用于判断读取期间是否有新写入。
  seq: number
  // 最新正位置：position=0 只合并 watched，不抹掉正位置；主动回拖产生的新位置照常覆盖（不取最大值）。
  position: number
  // 产生当前正位置的那次 record 的序号：只有这一序号的成功写入才能确认当前位置。
  positionSeq: number
  // 当前正位置是否已被服务端确认；失败或尚未返回时保持 false。
  confirmed: boolean
  // 已看只会 false→true，不可逆。
  watched: boolean
}

export class PlaybackLedger {
  private nextSeq = 0
  private readonly entries = new Map<number, LedgerEntry>()

  // 立即记录并分配递增序号。
  record(token: string | null, episodeId: number, position: number, watched: boolean): PlaybackStamp {
    const seq = ++this.nextSeq
    const entry = this.entries.get(episodeId) ?? { seq: 0, position: 0, positionSeq: 0, confirmed: true, watched: false }
    entry.seq = seq
    entry.watched = entry.watched || watched
    if (position > 0) {
      entry.position = position
      entry.positionSeq = seq
      entry.confirmed = false
    }
    this.entries.set(episodeId, entry)
    return { token, episodeId, seq, position, watched }
  }

  // 在 GET 进度前捕获读取栅栏：记下该集当时的序号，以及当前正位置是否仍待确认（含上次失败）。
  beginRead(episodeId: number): ReadFence {
    const entry = this.entries.get(episodeId)
    if (!entry) return { seq: 0, pending: false }
    return { seq: entry.seq, pending: entry.position > 0 && !entry.confirmed }
  }

  // 仅对应序号可确认当前位置，失败保留：旧序号的 ACK 不能卸下较新的待确认位置，
  // 失败时当前位置保持未确认，之后加载仍以本地最新正位置为准，直到新的写入成功。
  settle(stamp: PlaybackStamp, ok: boolean): void {
    if (!ok) return
    const entry = this.entries.get(stamp.episodeId)
    if (!entry || entry.positionSeq !== stamp.seq) return
    entry.confirmed = true
  }

  // 按 5.5 选择断点；未登记返回 remote。读取起始仍待确认/上次失败、读取期间序号增长，
  // 或至今尚未确认时，采用本地最新正位置；其余情况以 GET 结果为准。
  resume(episodeId: number, fence: ReadFence, remote: number): number {
    const entry = this.entries.get(episodeId)
    if (!entry || entry.position <= 0) return remote
    if (fence.pending || entry.seq !== fence.seq || !entry.confirmed) return entry.position
    return remote
  }
}
