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
	// MSVCRT 规则：空、含空格/制表/引号、或尾部 \ 时加引号；内部 " 翻倍；尾部 \ 翻倍
	cases := map[string]string{
		"plain":        "plain",
		"a b":          `"a b"`,
		"":             `""`,
		`he said "hi"`: `"he said ""hi"""`,
		`path\`:        `"path\\"`,
	}
	for in, want := range cases {
		if got := windowsQuote(in); got != want {
			t.Fatalf("windowsQuote(%q)=%q want %q", in, got, want)
		}
	}
}
