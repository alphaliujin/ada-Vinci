package execengine

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func callTool(t *testing.T, name string, args map[string]any) (map[string]any, *rpcError) {
	t.Helper()
	toolsMu.RLock()
	te, ok := toolsReg[name]
	toolsMu.RUnlock()
	if !ok {
		t.Fatalf("工具 %s 未注册", name)
	}
	b, _ := json.Marshal(args)
	res, rerr := te.h(&engine{}, context.Background(), b)
	if rerr != nil {
		return nil, rerr
	}
	// 结果经一次 JSON 往返，模拟 tools/call 线上视图
	// （数字统一为 float64、切片为 []any），与 engine.reply 的序列化一致。
	raw, err := json.Marshal(res)
	if err != nil {
		t.Fatalf("%s: 结果无法序列化: %v", name, err)
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatalf("%s: 结果非对象: %v", name, err)
	}
	return m, nil
}

func mustResult(t *testing.T, name string, args map[string]any) map[string]any {
	t.Helper()
	m, rerr := callTool(t, name, args)
	if rerr != nil {
		t.Fatalf("%s: %v", name, rerr)
	}
	return m
}

// TestFileToolsRejectWrongTypes 参数类型错误必须 -32602，不能把 offset 的
// 字符串静默当 0、把 mode 的字符串静默当默认权限。
func TestFileToolsRejectWrongTypes(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "f.txt")
	if err := os.WriteFile(path, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name string
		args map[string]any
	}{
		{"file_read", map[string]any{"path": path, "offset": "1000"}},
		{"file_write", map[string]any{"path": path, "data": "eA==", "mode": "0644"}},
		{"file_edit", map[string]any{"path": path, "oldText": 1, "newText": "y"}},
		{"file_list", map[string]any{"path": 1}},
		{"file_stat", map[string]any{"path": 1}},
		{"file_delete", map[string]any{"path": 1}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, rerr := callTool(t, tc.name, tc.args)
			if rerr == nil || rerr.Code != -32602 {
				t.Fatalf("%s 类型错误 = %v, want -32602", tc.name, rerr)
			}
		})
	}
}

func TestFileWriteReadRoundtrip(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "f.txt")
	data := []byte("hello ada")
	b64 := base64.StdEncoding.EncodeToString(data)
	mustResult(t, "file_write", map[string]any{"path": path, "data": b64})
	m := mustResult(t, "file_read", map[string]any{"path": path})
	if m["data"].(string) != b64 {
		t.Fatalf("读回不一致: %v", m["data"])
	}
	if int(m["totalSize"].(float64)) != len(data) {
		t.Fatalf("totalSize: %v", m["totalSize"])
	}
	if m["eof"] != true {
		t.Fatalf("短读应 eof=true: %v", m["eof"])
	}
}

func TestFileWriteEmptyData(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "empty.bin")
	// 预写内容：空 data（空字节的合法 base64）应截断为 0 字节。
	os.WriteFile(path, []byte("stale"), 0o644)
	m := mustResult(t, "file_write", map[string]any{"path": path, "data": ""})
	if m["written"].(float64) != 0 {
		t.Fatalf("空 data 应 written=0: %v", m)
	}
	st, err := os.Stat(path)
	if err != nil {
		t.Fatalf("文件应存在: %v", err)
	}
	if st.Size() != 0 {
		t.Fatalf("应截断为 0 字节: %d", st.Size())
	}
	// 缺 data 键仍应报 -32602。
	_, rerr := callTool(t, "file_write", map[string]any{"path": filepath.Join(dir, "x.bin")})
	if rerr == nil || rerr.Code != -32602 {
		t.Fatalf("缺 data 应 -32602: %v", rerr)
	}
}

func TestFileWriteMissingParent(t *testing.T) {
	path := filepath.Join(t.TempDir(), "missing", "x.bin")
	_, rerr := callTool(t, "file_write", map[string]any{"path": path, "data": ""})
	if rerr == nil || rerr.Code != -32602 {
		t.Fatalf("父目录不存在应 -32602: %v", rerr)
	}
}

func TestFileReadPagination(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "p.bin")
	os.WriteFile(path, []byte("0123456789"), 0o644)
	m := mustResult(t, "file_read", map[string]any{"path": path, "offset": 3, "limit": 4})
	if m["data"].(string) != base64.StdEncoding.EncodeToString([]byte("3456")) {
		t.Fatalf("分页错误: %v", m["data"])
	}
	if m["eof"] != false {
		t.Fatalf("读满 limit 应 eof=false: %v", m["eof"])
	}
}

func TestFileReadEOFAtBoundary(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "boundary.bin")
	os.WriteFile(path, []byte("abcd"), 0o644)
	// 文件大小恰为 limit 整数倍：最后一页读满且 eof=false。
	m := mustResult(t, "file_read", map[string]any{"path": path, "limit": 4})
	if m["data"].(string) != base64.StdEncoding.EncodeToString([]byte("abcd")) {
		t.Fatalf("满页读错误: %v", m["data"])
	}
	if m["eof"] != false {
		t.Fatalf("满页应 eof=false: %v", m["eof"])
	}
	// 下一页 offset == size：0 字节短读，应返回空数据 eof=true 而非错误。
	m = mustResult(t, "file_read", map[string]any{"path": path, "offset": 4})
	if m["data"].(string) != "" {
		t.Fatalf("EOF 边界应返回空数据: %v", m["data"])
	}
	if m["eof"] != true {
		t.Fatalf("EOF 边界应 eof=true: %v", m["eof"])
	}
}

func TestFileEditUnique(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "e.txt")
	os.WriteFile(path, []byte("foo bar foo"), 0o644)
	m := mustResult(t, "file_edit", map[string]any{"path": path, "oldText": "bar", "newText": "baz"})
	if m["replaced"].(float64) != 1 {
		t.Fatalf("replaced: %v", m)
	}
	b, _ := os.ReadFile(path)
	if string(b) != "foo baz foo" {
		t.Fatalf("内容: %q", b)
	}
	_, rerr := callTool(t, "file_edit", map[string]any{"path": path, "oldText": "foo", "newText": "x"})
	if rerr == nil || rerr.Code != ErrCodeNotUnique {
		t.Fatalf("非唯一应 -32002: %v", rerr)
	}
}

func TestFileEditZeroMatches(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "e0.txt")
	os.WriteFile(path, []byte("foo bar"), 0o644)
	// 零匹配也属"非唯一匹配"（spec §4.2：strings.Count==1 才允许），应 -32002。
	_, rerr := callTool(t, "file_edit", map[string]any{"path": path, "oldText": "zzz", "newText": "x"})
	if rerr == nil || rerr.Code != ErrCodeNotUnique {
		t.Fatalf("零匹配应 -32002: %v", rerr)
	}
	b, _ := os.ReadFile(path)
	if string(b) != "foo bar" {
		t.Fatalf("零匹配不应改动文件: %q", b)
	}
}

func TestFileListSortedSingleLevel(t *testing.T) {
	dir := t.TempDir()
	os.Mkdir(filepath.Join(dir, "sub"), 0o755)
	os.WriteFile(filepath.Join(dir, "b.txt"), []byte("12"), 0o644)
	os.WriteFile(filepath.Join(dir, "a.txt"), []byte("1"), 0o644)
	m := mustResult(t, "file_list", map[string]any{"path": dir})
	entries := m["entries"].([]any)
	if len(entries) != 3 {
		t.Fatalf("应含 sub/a/b 三项: %v", entries)
	}
	first := entries[0].(map[string]any)
	if first["name"] != "a.txt" {
		t.Fatalf("应按名排序: %v", entries)
	}
	for _, e := range entries {
		em := e.(map[string]any)
		if em["name"] == "sub" && em["isDir"] != true {
			t.Fatalf("sub 应 isDir: %v", em)
		}
		if _, err := time.Parse(time.RFC3339, em["modTime"].(string)); err != nil {
			t.Fatalf("modTime 非 RFC3339: %v", em["modTime"])
		}
	}
}

func TestFileStat(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "s.txt")
	os.WriteFile(path, []byte("12345"), 0o644)
	m := mustResult(t, "file_stat", map[string]any{"path": path})
	if int(m["size"].(float64)) != 5 || m["isDir"] != false {
		t.Fatalf("stat: %v", m)
	}
	if m["mode"] == nil || m["mode"].(string) == "" {
		t.Fatalf("mode 应非空: %v", m)
	}
}

func TestFileDelete(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "d.txt")
	os.WriteFile(path, []byte("x"), 0o644)
	m := mustResult(t, "file_delete", map[string]any{"path": path})
	if m["deleted"] != true {
		t.Fatalf("deleted: %v", m)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("文件应已删除")
	}
	// 非空目录拒绝
	sub := filepath.Join(dir, "sub")
	os.Mkdir(sub, 0o755)
	os.WriteFile(filepath.Join(sub, "x"), []byte("x"), 0o644)
	_, rerr := callTool(t, "file_delete", map[string]any{"path": sub})
	if rerr == nil {
		t.Fatal("非空目录应报错")
	}
}

// TestClampFileReadLimit 回归：limit 由客户端控制且此前无上限——1<<40 会令
// make([]byte, limit) 直接 OOM，中等值经 base64 放大后也可能超出 spec §4.5
// 的 64 MiB NDJSON 行上限（base64 膨胀 4/3）。钳制必须落在 [default, 32 MiB]。
func TestClampFileReadLimit(t *testing.T) {
	cases := []struct {
		in, want int64
	}{
		{0, 262144},
		{-5, 262144},
		{1024, 1024},
		{maxFileReadLimit, maxFileReadLimit},
		{maxFileReadLimit + 1, maxFileReadLimit},
		{1 << 40, maxFileReadLimit},
	}
	for _, c := range cases {
		if got := clampFileReadLimit(c.in); got != c.want {
			t.Errorf("clampFileReadLimit(%d) = %d, want %d", c.in, got, c.want)
		}
	}
}

// TestFileEditRejectsOversized 回归：file_edit 需整文件读入并做字符串拷贝，
// 无上限时大文件可直接 OOM。超限必须在读取前以 -32602 拒绝。
func TestFileEditRejectsOversized(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "big.bin")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(int64(maxFileEditBytes) + 1); err != nil {
		f.Close()
		t.Fatal(err)
	}
	f.Close()
	_, rerr := callTool(t, "file_edit", map[string]any{"path": path, "oldText": "x", "newText": "y"})
	if rerr == nil || rerr.Code != -32602 {
		t.Fatalf("超大文件应 -32602: %v", rerr)
	}
}

func TestFileNotFoundCode(t *testing.T) {
	_, rerr := callTool(t, "file_read", map[string]any{"path": "/definitely/not/exist"})
	if rerr == nil || rerr.Code != ErrCodeNotFound {
		t.Fatalf("缺失应 -32003: %v", rerr)
	}
}
