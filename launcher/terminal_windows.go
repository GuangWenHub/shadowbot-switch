package main

import (
	_ "embed"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"golang.org/x/sys/windows"
)

//go:embed local_terminal.ps1
var terminalDriver string

func localTerminal(probe bool) (int, error) {
	var token windows.Token
	if err := windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_QUERY|windows.TOKEN_DUPLICATE, &token); err != nil {
		return 1, err
	}
	defer token.Close()
	// ShadowBot redirects PATH and profile directories in its own process.
	env, err := token.Environ(false)
	if err != nil {
		return 1, fmt.Errorf("读取 Windows 登录环境失败: %w", err)
	}
	var shell string
	for _, pair := range env {
		key, value, _ := strings.Cut(pair, "=")
		if !strings.EqualFold(key, "Path") {
			continue
		}
		for _, dir := range filepath.SplitList(value) {
			if !filepath.IsAbs(dir) {
				continue
			}
			path := filepath.Join(dir, "pwsh.exe")
			if info, err := os.Stat(path); err == nil && !info.IsDir() {
				shell = path
				break
			}
		}
		break
	}
	if shell == "" {
		return 1, fmt.Errorf("Windows 登录用户的 PATH 中找不到 pwsh.exe，请安装 PowerShell 7 并检查 PATH")
	}
	// Read the exact approved script through stdin, outside Windows argv quoting and length limits.
	script := terminalDriver
	if probe {
		script = "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); (Get-Process -Id $PID).Path; $PSVersionTable.PSVersion.ToString()"
	}
	cmd := exec.Command(shell, "-NoLogo", "-NoProfile", "-NonInteractive", "-OutputFormat", "Text", "-Command", script)
	cmd.Env = env
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	return supervise(cmd)
}
