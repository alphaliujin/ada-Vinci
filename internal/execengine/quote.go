package execengine

import "strings"

// shellQuote POSIX sh 单引号转义：'a b' → 'a b'；含 ' 时切出引号段。
func shellQuote(s string) string {
	if s == "" {
		return "''"
	}
	if !strings.ContainsAny(s, ` |&;<>()$\"'*?[]#~=%!{},)`) {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// windowsQuote Windows MSVCRT 命令行参数转义：
// 需加引号条件：空、含空格/制表/引号、或以 \ 结尾；内部 " 翻倍；尾部 \ 翻倍。
func windowsQuote(s string) string {
	needQuotes := s == "" || strings.ContainsAny(s, " \t\"") || strings.HasSuffix(s, `\`)
	if !needQuotes {
		return s
	}
	// 统计尾部反斜杠数
	n := 0
	for i := len(s) - 1; i >= 0 && s[i] == '\\'; i-- {
		n++
	}
	quoted := strings.ReplaceAll(s, `"`, `""`)
	if n > 0 {
		quoted += strings.Repeat(`\`, n) // 尾部 \ 在闭引号前翻倍
	}
	return `"` + quoted + `"`
}
