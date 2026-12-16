import type { UnidentifiedFile } from '../types/library'

// 收件箱候选索引（契约 4.7 C7）：目录键（/ 统一分隔符，空目录有效）→ bangumiId → 文件名集合，
// 供卡片计数和点击提交共用。整份列表 O(候选总数) 建表一次，卡片计数 O(1)。
export type InboxIndex = ReadonlyMap<string, ReadonlyMap<number, ReadonlySet<string>>>

// 目录键：反斜杠统一为 /；空字符串（根目录）是有效键，不做裁剪或归一成其它值。
function dirKey(filePath: string) {
  return filePath.replace(/\\/g, '/')
}

// 建表：同目录且候选含该 bangumi id 的文件名，按列表首次出现顺序、精确文件名去重（Set 保序）。
export function buildInboxIndex(files: readonly UnidentifiedFile[]): InboxIndex {
  const index = new Map<string, Map<number, Set<string>>>()
  for (const file of files) {
    const key = dirKey(file.file_path)
    let byBangumi = index.get(key)
    if (!byBangumi) {
      byBangumi = new Map()
      index.set(key, byBangumi)
    }
    for (const candidate of file.candidates ?? []) {
      let names = byBangumi.get(candidate.id)
      if (!names) {
        names = new Set()
        byBangumi.set(candidate.id, names)
      }
      names.add(file.file_name)
    }
  }
  return index
}

function lookup(index: InboxIndex, file: UnidentifiedFile, bangumiId: number): ReadonlySet<string> | undefined {
  return index.get(dirKey(file.file_path))?.get(bangumiId)
}

// 同目录会被一并提交的文件数（含本文件）：被点击的文件不在集合中（手动搜索的 ID 不在其候选里）时计 1 次。
export function siblingCount(index: InboxIndex, file: UnidentifiedFile, bangumiId: number): number {
  const names = lookup(index, file, bangumiId)
  if (!names) return 1
  return names.has(file.file_name) ? names.size : names.size + 1
}

// 提交时才展开集合：被点击的文件不在集合中时放首位一次，其余保持首次出现顺序。
export function siblingNames(index: InboxIndex, file: UnidentifiedFile, bangumiId: number): string[] {
  const names = lookup(index, file, bangumiId)
  if (!names) return [file.file_name]
  const list = [...names]
  if (!names.has(file.file_name)) list.unshift(file.file_name)
  return list
}
