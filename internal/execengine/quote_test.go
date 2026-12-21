package execengine

import "testing"

func TestShellQuote(t *testing.T) {
	cases := map[string]string{
		"plain":  `'plain'`,
		"a b":    `'a b'`,
		"it's":   `'it'\''s'`,
		"a$b":    `'a$b'`,
		"":       "''",
		"a`id`b": "'a`id`b'",
		"a\tb":   "'a\tb'",
		"a\nb":   "'a\nb'",
		"a\rb":   "'a\rb'",
	}
	for in, want := range cases {
		if got := shellQuote(in); got != want {
			t.Fatalf("shellQuote(%q)=%q want %q", in, got, want)
		}
	}
}

func TestWindowsQuoteQuotesNewlines(t *testing.T) {
	// CR/LF 由 buildCmdline 在 Windows 上直接拒绝；这里钉死 quote 本身也会
	// 加引号，避免未来有人只删掉拒绝逻辑后裸传换行。
	for _, in := range []string{"a\nb", "a\rb"} {
		got := windowsQuote(in)
		if len(got) < 2 || got[0] != '"' || got[len(got)-1] != '"' {
			t.Fatalf("windowsQuote(%q)=%q，应加双引号", in, got)
		}
	}
}

// TestValidateWindowsArgRejectsCmdUnsafeCharacters 钉死 cmd 解析层的注入面：
// 引号可闭合引号状态让 & 等成为命令分隔符，% 在引号外展开，换行拆命令。
func TestValidateWindowsArgRejectsCmdUnsafeCharacters(t *testing.T) {
	for _, bad := range []string{`x"&calc&"y`, "a%PATH%b", "a\r\nb", "a\nb"} {
		if err := validateWindowsArg(bad); err == nil {
			t.Fatalf("validateWindowsArg(%q) 应拒绝", bad)
		}
	}
	for _, ok := range []string{"plain", "a b", `a\b`, "-test.run=^TestHelperProcessWindows$"} {
		if err := validateWindowsArg(ok); err != nil {
			t.Fatalf("validateWindowsArg(%q) = %v", ok, err)
		}
	}
}

func TestWindowsQuote(t *testing.T) {
	// MSVCRT 规则：空、含空格/制表/引号、或尾部 \ 时加引号；引号前反斜杠翻倍、
	// 引号以 \" 转义；尾部 \ 翻倍；其余反斜杠原样。Task 8 的引号翻倍（""）
	// 写法在 MSVCRT argv 解析下丢引号且 a\"b 无法回读，按完整规则修正。
	cases := map[string]string{
		"plain":        "plain",
		"a b":          `"a b"`,
		"":             `""`,
		`he said "hi"`: `"he said \"hi\""`,
		`a\"b`:         `"a\\\"b"`,
		`a\b c`:        `"a\b c"`,
		`path\`:        `"path\\"`,
		`C:\dir\`:      `"C:\dir\\"`,
		`a\b`:          `a\b`, // 无空白/引号/尾随 \，无需加引号
		// cmd 元字符必须加引号，否则会被当作命令分隔/重定向/分组解析（注入面）。
		`a&b`:   `"a&b"`,
		`a|b`:   `"a|b"`,
		`a<b>c`: `"a<b>c"`,
		`a^b`:   `"a^b"`,
		`(a)`:   `"(a)"`,
		// 已知限制：%NAME% 由 cmd 在解析前展开，引号无法阻断；此处仅钉死
		// 「不加引号」的现状，字面 % 由调用方处理。
		`a%b%c`: `a%b%c`,
	}
	for in, want := range cases {
		if got := windowsQuote(in); got != want {
			t.Fatalf("windowsQuote(%q)=%q want %q", in, got, want)
		}
	}
}
