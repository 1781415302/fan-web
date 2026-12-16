package database

import (
	"database/sql"
	"path"
	"strings"
)

// FileKey 已关联文件的规范键：Dir 为相对目录（/ 分隔，根为空串），Name 为文件名（契约 4.2）。
type FileKey struct {
	Dir  string
	Name string
}

// NewFileKey 构造规范键：两字段反斜杠转 /；目录去两端空白后 path.Clean，根 "." 转空串；
// 文件名不改大小写和空格（契约 4.2）。
func NewFileKey(dir, name string) FileKey {
	d := strings.TrimSpace(strings.ReplaceAll(dir, "\\", "/"))
	d = path.Clean(d)
	if d == "." {
		d = ""
	}
	return FileKey{Dir: d, Name: strings.ReplaceAll(name, "\\", "/")}
}

// fwbRowQueryer 可在 *sql.DB 或 *sql.Tx 上执行查询：LoadAssociations 用连接池，
// 收件箱事务（UpsertUnidentifiedFiles / InboxScan.Finish）在同一事务内复读归属。
type fwbRowQueryer interface {
	Query(query string, args ...any) (*sql.Rows, error)
}

// LoadAssociations 单条 SELECT JOIN 返回所有已关联文件键；多行同键只代表占用（契约 4.2）。
// 键由 NewFileKey(animes.file_path, episodes.file_path) 构造；任一路径为 NULL 的行
// 与 IsFileAssociated 一致视为未关联。调用方（服务层）需先 NormalizeRelDir 再构造查询键。
func LoadAssociations() (map[FileKey]struct{}, error) {
	return fwbLoadAssociations(DB)
}

func fwbLoadAssociations(q fwbRowQueryer) (map[FileKey]struct{}, error) {
	rows, err := q.Query(
		"SELECT a.file_path, ep.file_path " +
			"FROM episodes ep " +
			"JOIN animes a ON ep.anime_id = a.id",
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	keys := make(map[FileKey]struct{})
	for rows.Next() {
		var dir, name sql.NullString
		if err := rows.Scan(&dir, &name); err != nil {
			return nil, err
		}
		if !dir.Valid || !name.Valid {
			continue
		}
		keys[NewFileKey(dir.String, name.String)] = struct{}{}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return keys, nil
}

// IsFileAssociated 判断给定文件是否已被关联为某番剧的剧集。
// fileName 为文件名（episodes.file_path 存储的正是文件名），dirPath 为文件所在相对目录
// （animes.file_path 存储的正是相对目录）。两端路径统一把反斜杠替换为斜杠后再比较，
// 以兼容 Windows（\）与类 Unix（/）分隔符不一致导致的漏判（ListAnimesByFilePath 已
// 提示同类分隔符敏感性）。当前数据形态为相对文件名+相对目录，故按此精确匹配；若将来
// 改为全路径存储，需调整为按 episode id 或规范化全路径关联。
func IsFileAssociated(fileName, dirPath string) (bool, error) {
	var count int
	err := DB.QueryRow(
		"SELECT COUNT(*) "+
			"FROM episodes ep "+
			"JOIN animes a ON ep.anime_id = a.id "+
			"WHERE REPLACE(ep.file_path, '\\', '/') = REPLACE(?, '\\', '/') "+
			"  AND REPLACE(a.file_path, '\\', '/') = REPLACE(?, '\\', '/')",
		fileName, dirPath,
	).Scan(&count)
	return count > 0, err
}
