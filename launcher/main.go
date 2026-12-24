package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"golang.org/x/sys/windows"
)

const protocolVersion = "1.18.12"

type installation struct {
	RuntimeRelease string                    `json:"runtimeRelease"`
	PiVersion      string                    `json:"piVersion"` // Legacy manifests only.
	Runtime        *runtimePointer           `json:"runtime"`
	Harnesses      map[string]harnessRelease `json:"harnesses"`
	Bundled        *bundledHarness           `json:"bundled"`
}

var releaseID = regexp.MustCompile(`^[0-9a-f]{64}$`)

type modeState struct {
	Mode string `json:"mode"`
}

func readJSON(path string, value any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, value)
}

var versionPrefix = regexp.MustCompile(`^\d+\.\d+\.\d+`)

func versionFor(executable string) string {
	home, err := stateDirectory(executable)
	var install installation
	if err == nil && readJSON(filepath.Join(home, "install.json"), &install) == nil && install.Bundled != nil && versionPrefix.MatchString(install.Bundled.Version) {
		return install.Bundled.Version
	}
	return protocolVersion
}

func main() {
	code, err := run(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, "ShadowBot Switch:", err)
	}
	os.Exit(code)
}

func run(args []string) (int, error) {
	if len(args) == 1 && (args[0] == "local-terminal" || args[0] == "local-terminal-probe") {
		return localTerminal(args[0] == "local-terminal-probe")
	}
	executable, err := os.Executable()
	if len(args) == 1 && (args[0] == "--version" || args[0] == "-v") {
		fmt.Println(versionFor(executable))
		return 0, nil
	}
	if err != nil {
		return 1, fmt.Errorf("locate launcher executable: %w", err)
	}
	home, err := stateDirectory(executable)
	if err != nil {
		return 1, err
	}
	return runAt(home, args)
}

func stateDirectory(executable string) (string, error) {
	// ShadowBot redirects the child's profile directories into the workspace. The
	// installed entry uses its own locator so the workspace environment stays intact.
	var location struct {
		Home string `json:"home"`
	}
	if err := readJSON(executable+".shadowbot-pi.json", &location); err == nil {
		if !filepath.IsAbs(location.Home) {
			return "", errors.New("installed launcher location must be absolute")
		}
		return filepath.Clean(location.Home), nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("read launcher location: %w", err)
	}
	if strings.EqualFold(filepath.Base(executable), "shadowbot-pi.exe") {
		return filepath.Dir(executable), nil
	}
	return "", errors.New("project locator is missing; run install.ps1")
}

func runAt(home string, args []string) (int, error) {
	var install installation
	if err := readJSON(filepath.Join(home, "install.json"), &install); err != nil {
		return 1, fmt.Errorf("read installation manifest: %w", err)
	}
	runtime, err := controlRuntime(home, install)
	if err != nil {
		return 1, err
	}
	if _, err := os.Stat(filepath.Join(home, "activation.pending.json")); !errors.Is(err, os.ErrNotExist) &&
		(len(args) == 0 || (args[0] != "doctor" && args[0] != "status" && args[0] != "help")) {
		return 1, errors.New("installation activation requires recovery before starting the agent")
	}
	env := append(os.Environ(), "SHADOWBOT_SWITCH_HOME="+home)
	if len(args) > 0 && (args[0] == "doctor" || args[0] == "status" || args[0] == "help" || args[0] == "config" || args[0] == "apps" || args[0] == "skills" || args[0] == "mcp" || args[0] == "reload" || args[0] == "harnesses") {
		cmd := exec.Command(filepath.Join(runtime, "node.exe"), append([]string{filepath.Join(runtime, "service", "control.js")}, args...)...)
		cmd.Env = env
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		cmd.Stdin = os.Stdin
		return supervise(cmd)
	}
	if _, err := os.Stat(filepath.Join(home, "switch.pending.json")); !errors.Is(err, os.ErrNotExist) {
		return 1, errors.New("backend switch requires recovery before starting the agent")
	}
	var state modeState
	if err := readJSON(filepath.Join(home, "backend.json"), &state); err != nil {
		return 1, fmt.Errorf("read backend mode: %w", err)
	}
	if len(args) == 0 {
		return 2, errors.New("expected serve, --version, or doctor")
	}
	if args[0] != "serve" {
		return 2, errors.New("unsupported OpenCode command")
	}
	bundled, err := bundledID(install)
	if err != nil {
		return 1, err
	}
	if state.Mode != bundled && state.Mode != "observe" {
		record, ok := install.Harnesses[state.Mode]
		if !ok {
			record, ok = legacyHarness(install, state.Mode)
		}
		if !ok {
			return 1, errors.New("selected harness is not installed")
		}
		if record.Legacy && install.Runtime == nil {
			runtime, err = legacyRuntime(home, install)
		} else {
			runtime, err = releaseDirectory(home, runtimePointer{Harness: state.Mode, Release: record.Release})
		}
		if err != nil {
			return 1, err
		}
		if !safeRelative(record.Launch.Executable) {
			return 1, errors.New("invalid harness executable")
		}
		launchArgs := make([]string, 0, len(record.Launch.Args)+len(args))
		for _, arg := range record.Launch.Args {
			launchArgs = append(launchArgs, strings.ReplaceAll(arg, "{runtime}", runtime))
		}
		cmd := exec.Command(filepath.Join(runtime, record.Launch.Executable), append(launchArgs, args...)...)
		cmd.Env = append(env, "SHADOWBOT_HARNESS="+state.Mode)
		if record.Legacy {
			cmd.Env = legacyEnvironment(cmd.Env, home)
		}
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		return supervise(cmd)
	}
	if state.Mode == "observe" && (install.Runtime != nil || install.PiVersion != "") {
		return 1, errors.New("observe is only available for legacy installations")
	}
	backup := filepath.Join(home, "original", "opencode.exe")
	if _, err := os.Stat(backup); err != nil {
		return 1, errors.New("original OpenCode backup is missing; run use original")
	}
	if state.Mode == bundled {
		cmd := exec.Command(backup, args...)
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		return supervise(cmd)
	}
	return observe(home, backup, args)
}

func supervise(cmd *exec.Cmd) (int, error) {
	parent, err := parentExit()
	if err != nil {
		return 1, err
	}
	job, err := startInJob(cmd)
	if err != nil {
		return 1, fmt.Errorf("start backend: %w", err)
	}
	defer windows.CloseHandle(job)
	exited := make(chan error, 1)
	go func() { exited <- cmd.Wait() }()
	interrupt := make(chan os.Signal, 1)
	signal.Notify(interrupt, os.Interrupt)
	defer signal.Stop(interrupt)
	select {
	case err := <-exited:
		var status *exec.ExitError
		if errors.As(err, &status) {
			return status.ExitCode(), nil
		}
		if err != nil {
			return 1, err
		}
		return 0, nil
	case <-parent:
		return 0, nil
	case <-interrupt:
		return 130, nil
	}
}

func observeAddresses(args []string) (string, []string, error) {
	var upstream []string
	upstream = append(upstream, "serve")
	host := "127.0.0.1"
	port := "0"
	for i := 1; i < len(args); i++ {
		flag, value, assigned := strings.Cut(args[i], "=")
		switch flag {
		case "--port", "--hostname":
			if !assigned {
				i++
				if i == len(args) {
					return "", nil, fmt.Errorf("missing value for %s", flag)
				}
				value = args[i]
			}
			if flag == "--port" {
				port = value
			} else {
				host = value
			}
		case "--mdns", "--mdns-domain":
			return "", nil, errors.New("observe requires a loopback listener without mDNS")
		default:
			upstream = append(upstream, args[i])
		}
	}
	if n, err := strconv.ParseUint(port, 10, 16); err != nil || n > 65535 {
		return "", nil, errors.New("invalid listen port")
	}
	if host == "localhost" {
		host = "127.0.0.1"
	}
	if ip := net.ParseIP(host); ip == nil || !ip.IsLoopback() {
		return "", nil, errors.New("observe requires a loopback listener")
	}
	return net.JoinHostPort(host, port), upstream, nil
}
