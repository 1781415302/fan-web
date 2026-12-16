# 服务端辅助匹配 API

从 fan-web **v1.6.0** 起，下载脚本、Hermes 等工具可以在视频写入服务器的视频库后调用 `POST /api/library/assist-match`。fan-web 会解析指定文件、匹配 Bangumi 条目并核对集号。调用方可以先查看匹配结果，也可以直接提交入库。服务端需启用默认的 `v2` 匹配引擎。

## 创建密钥

使用管理员账号登录 Web，进入「用户管理 → API 密钥（外部工具接入）」，创建并复制密钥。完整密钥只在创建时显示一次。将它保存在下载工具的密钥配置中，请求使用 `X-API-Key: fw_…`；也支持 `Authorization: Bearer fw_…`。管理员登录 JWT 可通过 `Authorization: Bearer <JWT>` 调用同一接口。

API Key 具有媒体库管理权限，应只交给受信任的工具。远程调用使用 HTTPS，密钥泄露后在用户管理页吊销并更换。

## 先预览，再提交

假设服务器的视频根目录是 `/srv/anime`，已下载的文件在 `/srv/anime/ReZero/Season4`。下例用 Bash 和 curl，按实际服务器地址和文件名替换示例值。在终端输入完整 API Key。

```bash
FAN_WEB_URL='https://fan-web.example.com'
read -rsp 'fan-web API Key: ' FAN_WEB_API_KEY
printf '\n'

curl -sS "${FAN_WEB_URL}/api/library/assist-match" \
  -H "X-API-Key: ${FAN_WEB_API_KEY}" \
  -H 'Content-Type: application/json' \
  --data-binary @- <<'JSON'
{
  "file_path": "ReZero/Season4",
  "file_names": ["Re.Zero.S04E12.mkv", "Re.Zero.S04E13.mkv"],
  "bangumi_id": 633836,
  "episode_offset": 11,
  "auto_commit": false
}
JSON
```

预览（`auto_commit: false`）与提交走同一套全批检查：文件路径、引擎与归属先校验，再匹配章节，最后按将要提交的计划核对整批覆盖、集号偏移、重复集号或章节、与已有剧集的占号冲突及文件归属。同一份数据下，预览能得到 `matched` 时提交也能入库，预览报出的问题提交时同样会报。预览不创建番剧、不写剧集，也不写收件箱。服务器不在两次请求之间缓存计划，提交时会按当时的数据库与磁盘状态重新计算。

收到 `code: 0` 和 `data.status: "matched"` 后，核对 `data.candidate`（如条目 `633836`，第四季夺还篇）与 `data.bindings`（如文件号 12、13 对应条目内第 1、2 集）。确认后，把请求中的 `auto_commit` 改为 `true`，其余字段保持一致并重发。收到 `committed` 后，可以从 `data.anime.id` 取得 fan-web 内部番剧 ID。已入库的同一批文件符合归属条件时，重复调用会返回已有记录。`bindings` 只列出本次请求的文件，不包含该番剧已有的其他集。

指定 `bangumi_id` 后，服务器直接用该 Bangumi 条目的章节解释文件集号。这里选择第四季夺还篇（`633836`），用 `episode_offset: 11` 将文件号 12、13 换算为条目内第 1、2 集。偏移必须小于每个待换算的文件号，且仅适用于条目总话数已知、原始编号超过该条目总话数的累计编号。文件本来就按条目内集号命名时，省略偏移即可。只处理一个文件时，也可以直接把它的相对路径放进 `file_path`，省略 `file_names`。

## 让服务器推断条目

不知道 Bangumi ID 时，省略 `bangumi_id`。服务器可以只根据文件名和目录匹配，也可以使用 `title_hint` 和 `season_hint` 缩小范围。优先提供包含续作或分篇的完整标题。先用 `auto_commit: false` 看候选与集号，例如：

```json
{
  "file_path": "ReZero/Season4",
  "file_names": ["Re.Zero.S04E12.mkv", "Re.Zero.S04E13.mkv"],
  "title_hint": "Re：从零开始的异世界生活 第四季 夺还篇",
  "season_hint": 4,
  "auto_commit": false
}
```

候选证据不足时会返回 `review_required`。核对 Bangumi 上的具体条目后，可用上面的 ID 请求预览。如果同一目录混有不同作品或分篇，请用 `file_names` 分开提交。

## 请求字段

| 字段 | 用法 |
| --- | --- |
| `file_path` | 相对于 **fan-web 服务器的视频根目录**的目录或单个视频文件，例如 `ReZero/Season4`。空字符串表示视频根目录。 |
| `file_names` | 目录模式下，可指定同目录内的文件名数组，文件名不带路径；重复的文件名只保留第一次出现。省略时处理该目录层级尚未关联的视频，不递归子目录。单文件路径可省略此字段。服务器只解释这里列出的文件：同目录其他文件不会被认领、改名或移出收件箱，目标番剧已有的剧集保持原样，不会被重新编号，也不会因为磁盘上找不到而被删除。显式列出、已归属的文件不再参与匹配。 |
| `bangumi_id` | 已知的 Bangumi 条目 ID，填正整数。省略或为 0 时，服务器从文件名、目录及可选提示推断候选。 |
| `title_hint`、`season_hint` | 自动推断使用的作品名和季号。应只把同一作品、同一季的文件放在同一批中。 |
| `episode_offset` | 从文件号减去的偏移量，默认 0。 |
| `auto_commit` | `false` 只预览，不变更番剧、剧集或收件箱。API Key 的最近使用时间仍可能更新。默认 `true`，允许入库及写入收件箱。 |

## 如何处理响应

接口返回 JSON 信封 `{ "code": ..., "message": ..., "data": ... }`。业务响应使用 HTTP 200，客户端应先检查 `code`，再按 `data.status` 分支。

| `data.status`（`code=0`） | 含义 |
| --- | --- |
| `matched` | 预览已得到整批绑定。读取 `candidate` 和 `bindings`，每个绑定包含 `file_name` 与 `ep_number`。 |
| `committed` | 已入库，或请求中的文件已全部归属同一番剧。读取 `anime` 与 `episodes`。只有新建番剧时才返回 `created: true`；字段缺省等价于 `false`。 |
| `review_required` | 身份或章节证据不足，需要确认。读取 `reason` 和可用的 `candidates`，可以缩小文件范围、补充条目或修正偏移后重试。 |
| `no_match` | 未找到候选，或目标无法收纳整批指定文件。读取 `reason` 和可用的 `file_names`。 |

自动推断未取得可提交结果时，`auto_commit: true` 会将待匹配文件写入未识别收件箱，供管理员复核；已被其他请求确认入库的文件不会被写回收件箱。指定 `bangumi_id` 后仍遇到章节问题时，按返回的 `reason` 处理。

常见的 `review_required` 情形：

- 新文件解释出的集号已被该番剧的其他剧集占用。磁盘上已找不到、但仍保留在库里的旧剧集同样占用其集号。管理员可以先在 Web 详情页「清理失效剧集」，或修正偏移后重试。
- 指定的 `bangumi_id` 详情返回 404（例如匿名不可见）。预览和提交都返回 `review_required`，提交不会留下空番剧。

`code` 非 0 时读取 `message` 与可用的 `data.reason`。`2001` 表示凭据无效或已吊销，`2002` 表示权限不足，`1001` 表示参数、路径或文件选择有误。`9999` 时根据原因处理，例如 `dir_mismatch` 表示条目已绑定到其他目录，`conflict` 表示文件归属或并发状态冲突（预览后剧集或归属又被修改时也会出现，重新预览即可），`upstream` 表示匹配依赖或服务操作失败，`unsupported_engine` 表示当前引擎不支持辅助匹配。请求被取消时同样返回 `upstream`：取消在写入剧集和收件箱之前生效，本请求新建且仍为空的番剧会被回滚。`message` 为「已提交入库但读取结果失败，请刷新后核验」时，入库已经提交；此时不要当作失败重做，先用相同参数预览或重发确认结果，重发会幂等返回 `committed`。

匹配同步执行，耗时取决于文件数量和 Bangumi 响应。调用方超时后，先预览或查询入库结果，再决定是否重试。
