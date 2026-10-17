package execengine

import "strings"

// shellQuote POSIX sh 单引号转义：每个非空参数一律用单引号包裹，空串亦然；
// 参数内部的单引号按 POSIX 惯用法切段。不做"安全字符"快路径——反引号/
// 制表/换行/CR 等裸传会被 shell 解释（命令替换、IFS 拆分、命令分隔）。
func shellQuote(s string) string {
	if s == "" {
		return "''"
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
