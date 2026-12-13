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

// windowsQuote Windows MSVCRT 命令行参数转义（规则见 MS 文档 "Parsing C
// Command-Line Arguments"；args 经 cmd → CreateProcess → 各程序 CRT argv 解析）：
//   - 空串、含空白/cmd 元字符（& | < > ^ ( )）/引号、或以 \ 结尾的参数整体加双引号；
//   - 引号前的连续反斜杠翻倍，引号本身用 \" 转义（a\"b → "a\\\"b"）；
//   - 闭引号前的尾部反斜杠翻倍；其余反斜杠原样保留。
//
// Task 8 曾只翻倍引号、不翻倍其前反斜杠，导致 a\"b 在 MSVCRT 解析下多出
// 转义语义；这里补全规则（引号改 \" 形式），否则含反斜杠+引号的参数无法回读。
//
// 限制：双引号能阻止 cmd 把 & | < > ^ ( ) 当作命令分隔/重定向符解析，但阻止不了
// %NAME% 环境变量展开（cmd 在解析前先做变量替换，展开不受引号约束）；需要字面
// % 的场景由调用方自行处理。延迟展开（!NAME!）默认 /v:off 不生效，故未纳入引号
// 触发集。
func windowsQuote(s string) string {
	needQuotes := s == "" || strings.ContainsAny(s, " \t\r\n\"&|<>^()") || strings.HasSuffix(s, `\`)
	if !needQuotes {
		return s
	}
	var b strings.Builder
	b.Grow(len(s) + 2)
	b.WriteByte('"')
	nBackslashes := 0 // 当前连续反斜杠数（字面量已写出，引号前需再翻一倍）
	for i := 0; i < len(s); i++ {
		switch c := s[i]; c {
		case '\\':
			nBackslashes++
			b.WriteByte('\\')
		case '"':
			// 引号前反斜杠翻倍，再以 \" 转义引号本身。
			for j := 0; j < nBackslashes; j++ {
				b.WriteByte('\\')
			}
			b.WriteString(`\"`)
			nBackslashes = 0
		default:
			nBackslashes = 0
			b.WriteByte(c)
		}
	}
	// 尾部反斜杠在闭引号前翻倍。
	for j := 0; j < nBackslashes; j++ {
		b.WriteByte('\\')
	}
	b.WriteByte('"')
	return b.String()
}
