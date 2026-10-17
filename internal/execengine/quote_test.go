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
	}
	for in, want := range cases {
		if got := windowsQuote(in); got != want {
			t.Fatalf("windowsQuote(%q)=%q want %q", in, got, want)
		}
	}
}
