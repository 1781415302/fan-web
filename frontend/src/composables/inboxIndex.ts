import type { UnidentifiedFile } from '../types/library'

// 收件箱候选索引（契约 4.7 C7）：目录键（/ 统一分隔符，空目录有效）→ bangumiId → 文件名集合，
// 供卡片计数和点击提交共用。
// FW_STAGE0：契约骨架，函数尚未实现，由 FI1 接管。
export type InboxIndex = ReadonlyMap<string, ReadonlyMap<number, ReadonlySet<string>>>

export function buildInboxIndex(_files: readonly UnidentifiedFile[]): InboxIndex {
  throw new Error('FW_STAGE0: buildInboxIndex 尚未实现')
}

export function siblingCount(_index: InboxIndex, _file: UnidentifiedFile, _bangumiId: number): number {
  throw new Error('FW_STAGE0: siblingCount 尚未实现')
}

export function siblingNames(_index: InboxIndex, _file: UnidentifiedFile, _bangumiId: number): string[] {
  throw new Error('FW_STAGE0: siblingNames 尚未实现')
}
