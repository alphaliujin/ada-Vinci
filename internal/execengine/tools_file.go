package execengine

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

func init() {
	registerTool("file_read", "读文件（分页，base64）",
		json.RawMessage(`{"type":"object","required":["path"],"properties":{"path":{"type":"string"},"offset":{"type":"integer","default":0},"limit":{"type":"integer","default":262144}}}`),
		toolFileRead)
	registerTool("file_write", "写文件（base64）",
		json.RawMessage(`{"type":"object","required":["path","data"],"properties":{"path":{"type":"string"},"data":{"type":"string"},"mode":{"type":"integer","default":420}}}`),
		toolFileWrite)
	registerTool("file_edit", "编辑文件（oldText 唯一匹配替换）",
		json.RawMessage(`{"type":"object","required":["path","oldText","newText"],"properties":{"path":{"type":"string"},"oldText":{"type":"string"},"newText":{"type":"string"}}}`),
		toolFileEdit)
	registerTool("file_list", "列目录（单层非递归）",
		json.RawMessage(`{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}`),
		toolFileList)
	registerTool("file_stat", "文件元信息",
		json.RawMessage(`{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}`),
		toolFileStat)
	registerTool("file_delete", "删除文件/空目录",
		json.RawMessage(`{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}`),
		toolFileDelete)
}

func notFound(path string) *rpcError {
	return &rpcError{Code: ErrCodeNotFound, Message: "目标不存在: " + path}
}

const (
	fileReadDefaultLimit = 262144
	maxFileReadLimit     = 32 << 20 // base64 后 ~42.7 MiB，为 spec §4.5 的 64 MiB 行上限留出 JSON 余量
	maxFileEditBytes     = 32 << 20 // file_edit 需整文件入内存并做 4x 瞬时拷贝
)

// statRegular 确认路径存在且是普通文件。FIFO/设备/套接字在 open/read 时
// 可能无限阻塞，而引擎只有单个串行 worker——必须在打开前拒绝。
func statRegular(path string) (os.FileInfo, *rpcError) {
	st, err := os.Stat(path)
	if err != nil {
		return nil, notFound(path)
	}
	if st.IsDir() {
		return nil, &rpcError{Code: -32602, Message: "path 是目录: " + path}
	}
	if !st.Mode().IsRegular() {
		return nil, &rpcError{Code: -32602, Message: "仅支持普通文件: " + path}
	}
	return st, nil
}

var errNotRegular = errors.New("not a regular file")

// openRegularReadWrite 以 O_RDWR|O_NONBLOCK 打开后再次 fstat；file_edit 在同一个
// 已打开 inode 上读取、截断与写回，避免 stat→open→按路径重写之间被换 symlink。
func openRegularReadWrite(path string) (*os.File, os.FileInfo, error) {
	f, err := os.OpenFile(path, os.O_RDWR|nonblockFlag, 0)
	if err != nil {
		return nil, nil, err
	}
	st, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, nil, err
	}
	if !st.Mode().IsRegular() {
		f.Close()
		return nil, nil, errNotRegular
	}
	return f, st, nil
}

// openRegularRead 以 O_NONBLOCK 打开后再次 fstat：stat 与 open 之间路径
// 可能被换成 FIFO，不能在 open(2) 上阻塞唯一的串行 worker。
func openRegularRead(path string) (*os.File, os.FileInfo, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|nonblockFlag, 0)
	if err != nil {
		return nil, nil, err
	}
	st, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, nil, err
	}
	if !st.Mode().IsRegular() {
		f.Close()
		return nil, nil, errNotRegular
	}
	return f, st, nil
}

// writeFileRegular 同样在 open 后校验类型；FIFO 的 O_WRONLY|O_NONBLOCK
// 无读者时返回 ENXIO，有读者时被 fstat 拒绝，两条路都不会阻塞。
func writeFileRegular(path string, data []byte, mode fs.FileMode) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC|nonblockFlag, mode)
	if err != nil {
		return err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return err
	}
	if !st.Mode().IsRegular() {
		return errNotRegular
	}
	_, err = f.Write(data)
	return err
}

// clampFileReadLimit 钳制客户端给的 limit：非正取默认值，超上限取上限，
// 防止 make([]byte, limit) 被任意大值 OOM 或产出超行上限的响应。
func clampFileReadLimit(limit int64) int64 {
	if limit <= 0 {
		return fileReadDefaultLimit
	}
	if limit > maxFileReadLimit {
		return maxFileReadLimit
	}
	return limit
}

// decodeFileArgs 严格解析文件工具参数：类型错误（如 offset 传字符串）
// 必须回 -32602，不能静默当成零值继续执行。
func decodeFileArgs(args json.RawMessage, v any) *rpcError {
	if err := json.Unmarshal(args, v); err != nil {
		return &rpcError{Code: -32602, Message: "参数格式错误: " + err.Error()}
	}
	return nil
}

func toolFileRead(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path   string `json:"path"`
		Offset int64  `json:"offset"`
		Limit  int64  `json:"limit"`
	}
	if rerr := decodeFileArgs(args, &p); rerr != nil {
		return nil, rerr
	}
	if p.Path == "" {
		return nil, &rpcError{Code: -32602, Message: "path 必填"}
	}
	p.Limit = clampFileReadLimit(p.Limit)
	if p.Offset < 0 {
		return nil, &rpcError{Code: -32602, Message: "offset 不得为负"}
	}
	st, rerr := statRegular(p.Path)
	if rerr != nil {
		return nil, rerr
	}
	f, opened, err := openRegularRead(p.Path)
	if err != nil {
		if errors.Is(err, errNotRegular) {
			return nil, &rpcError{Code: -32602, Message: "仅支持普通文件: " + p.Path}
		}
		return nil, notFound(p.Path)
	}
	defer f.Close()
	st = opened
	if _, err := f.Seek(p.Offset, 0); err != nil {
		return nil, &rpcError{Code: -32003, Message: "seek 失败: " + err.Error()}
	}
	buf := make([]byte, p.Limit)
	// ReadFull 循环读满缓冲区：FUSE/网络盘允许合法短读，单次 Read 会把
	// 未读完的文件误标 eof:true。
	n, err := io.ReadFull(f, buf)
	// EOF/短读是正常结束；其余错误即使已读出部分数据也必须报错，
	// 否则调用方会把截断内容当成完整文件。
	if err != nil && !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) {
		return nil, &rpcError{Code: -32003, Message: "读取失败: " + err.Error()}
	}
	eof := err != nil
	if n == 0 {
		// offset 位于或越过 EOF：0 字节属合法短读，返回空数据而非错误。
		return map[string]any{
			"data":      "",
			"totalSize": st.Size(),
			"eof":       true,
		}, nil
	}
	return map[string]any{
		"data":      base64.StdEncoding.EncodeToString(buf[:n]),
		"totalSize": st.Size(),
		"eof":       eof,
	}, nil
}

func toolFileWrite(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path string  `json:"path"`
		Data *string `json:"data"` // 指针：区分"缺键"与合法的空 base64（""）
		Mode uint32  `json:"mode"`
	}
	if rerr := decodeFileArgs(args, &p); rerr != nil {
		return nil, rerr
	}
	if p.Path == "" || p.Data == nil {
		return nil, &rpcError{Code: -32602, Message: "path/data 必填"}
	}
	raw, err := base64.StdEncoding.DecodeString(*p.Data)
	if err != nil {
		return nil, &rpcError{Code: -32602, Message: "data 非合法 base64"}
	}
	mode := fs.FileMode(0o644)
	if p.Mode != 0 {
		mode = fs.FileMode(p.Mode)
	}
	if rerr := checkWritableTarget(p.Path); rerr != nil {
		return nil, rerr
	}
	if err := writeFileRegular(p.Path, raw, mode); err != nil {
		if errors.Is(err, errNotRegular) {
			return nil, &rpcError{Code: -32602, Message: "仅支持普通文件: " + p.Path}
		}
		return nil, &rpcError{Code: -32003, Message: "写入失败: " + err.Error()}
	}
	return map[string]any{"written": len(raw)}, nil
}

// checkWritableTarget file_write 的前置检查。FIFO/设备在 open 阶段会无限
// 阻塞串行 worker，必须拒绝；不存在的路径只有在父目录可用时才允许新建。
// 越过 ErrNotExist 的 Stat 失败一律按拒绝处理（fail-closed）：Windows 命名
// 管道（\\.\pipe\x）等设备路径可能报告不存在，不能再当普通新文件去 open。
func checkWritableTarget(path string) *rpcError {
	st, err := os.Stat(path)
	switch {
	case err == nil:
		if !st.Mode().IsRegular() {
			return &rpcError{Code: -32602, Message: "仅支持普通文件: " + path}
		}
		return nil
	case !errors.Is(err, fs.ErrNotExist):
		return &rpcError{Code: -32602, Message: "无法检查目标文件: " + path}
	}
	dir := filepath.Dir(path)
	if di, err := os.Stat(dir); err != nil || !di.IsDir() {
		return &rpcError{Code: -32602, Message: "目标目录不存在或不可用: " + dir}
	}
	return nil
}

func toolFileEdit(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path    string `json:"path"`
		OldText string `json:"oldText"`
		NewText string `json:"newText"`
	}
	if rerr := decodeFileArgs(args, &p); rerr != nil {
		return nil, rerr
	}
	if p.Path == "" || p.OldText == "" {
		return nil, &rpcError{Code: -32602, Message: "path/oldText 必填"}
	}
	f, st, err := openRegularReadWrite(p.Path)
	if err != nil {
		if errors.Is(err, errNotRegular) {
			return nil, &rpcError{Code: -32602, Message: "仅支持普通文件: " + p.Path}
		}
		return nil, notFound(p.Path)
	}
	defer f.Close()
	if st.Size() > maxFileEditBytes {
		return nil, &rpcError{Code: -32602, Message: fmt.Sprintf(
			"文件过大（%d 字节，上限 %d），file_edit 需整文件读入", st.Size(), maxFileEditBytes)}
	}
	// open 后以 fstat 的大小为准并给读取加硬上限，防止检查后文件被写大导致 OOM。
	b, err := io.ReadAll(io.LimitReader(f, maxFileEditBytes+1))
	if err != nil {
		return nil, &rpcError{Code: -32003, Message: "读取失败: " + err.Error()}
	}
	if int64(len(b)) > maxFileEditBytes {
		return nil, &rpcError{Code: -32602, Message: fmt.Sprintf(
			"文件过大（超过上限 %d 字节），file_edit 需整文件读入", maxFileEditBytes)}
	}
	switch n := strings.Count(string(b), p.OldText); n {
	case 0:
		// spec §4.2：仅 strings.Count==1 允许；零匹配同样归 -32002。
		return nil, &rpcError{Code: ErrCodeNotUnique, Message: "oldText 未在文件中出现（-32002：需唯一匹配）"}
	case 1:
		nb := []byte(strings.Replace(string(b), p.OldText, p.NewText, 1))
		if _, err := f.Seek(0, io.SeekStart); err != nil {
			return nil, &rpcError{Code: -32003, Message: "写回失败: " + err.Error()}
		}
		if err := f.Truncate(0); err != nil {
			return nil, &rpcError{Code: -32003, Message: "写回失败: " + err.Error()}
		}
		if _, err := f.Write(nb); err != nil {
			return nil, &rpcError{Code: -32003, Message: "写回失败: " + err.Error()}
		}
		return map[string]any{"replaced": 1}, nil
	default:
		return nil, &rpcError{Code: ErrCodeNotUnique, Message: fmt.Sprintf("oldText 出现 %d 次，必须唯一", n)}
	}
}

func toolFileList(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path string `json:"path"`
	}
	if rerr := decodeFileArgs(args, &p); rerr != nil {
		return nil, rerr
	}
	if p.Path == "" {
		return nil, &rpcError{Code: -32602, Message: "path 必填"}
	}
	des, err := os.ReadDir(p.Path)
	if err != nil {
		return nil, notFound(p.Path)
	}
	sort.Slice(des, func(i, j int) bool { return des[i].Name() < des[j].Name() })
	entries := make([]map[string]any, 0, len(des))
	for _, de := range des {
		info, err := de.Info() // 符号链接不跟随：ReadDir 的 Lstat 语义
		if err != nil {
			continue
		}
		entries = append(entries, map[string]any{
			"name":    de.Name(),
			"size":    info.Size(),
			"isDir":   de.IsDir(),
			"modTime": info.ModTime().UTC().Format(time.RFC3339),
		})
	}
	return map[string]any{"entries": entries}, nil
}

func toolFileStat(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path string `json:"path"`
	}
	if rerr := decodeFileArgs(args, &p); rerr != nil {
		return nil, rerr
	}
	if p.Path == "" {
		return nil, &rpcError{Code: -32602, Message: "path 必填"}
	}
	st, err := os.Stat(p.Path)
	if err != nil {
		return nil, notFound(p.Path)
	}
	return map[string]any{
		"size":    st.Size(),
		"isDir":   st.IsDir(),
		"modTime": st.ModTime().UTC().Format(time.RFC3339),
		"mode":    fileModeString(st.Mode()),
	}, nil
}

func toolFileDelete(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path string `json:"path"`
	}
	if rerr := decodeFileArgs(args, &p); rerr != nil {
		return nil, rerr
	}
	if p.Path == "" {
		return nil, &rpcError{Code: -32602, Message: "path 必填"}
	}
	// Lstat：符号链接按链接本身判定，才能删除指向目录/悬空的链接
	// （与 file_list 的非跟随语义一致）；os.Stat 会跟随目标导致误判。
	st, err := os.Lstat(p.Path)
	if err != nil {
		return nil, notFound(p.Path)
	}
	if st.IsDir() {
		if des, _ := os.ReadDir(p.Path); len(des) > 0 {
			return nil, &rpcError{Code: -32602, Message: "目录非空，v1 不支持递归删除"}
		}
	}
	if err := os.Remove(p.Path); err != nil {
		return nil, &rpcError{Code: -32003, Message: "删除失败: " + err.Error()}
	}
	return map[string]any{"deleted": true}, nil
}
