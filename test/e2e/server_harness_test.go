package e2e

import (
	"bytes"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	protocol "github.com/heavyhorst/nrc/protocol-go"
)

const serverHost = "127.0.0.1"

var serverPort int

type serverProcess struct {
	cmd    *exec.Cmd
	logs   bytes.Buffer
	shared bool
	exited bool
}

var (
	serverBuildOnce sync.Once
	serverBuildPath string
	serverBuildErr  error
	serverBuildLogs string

	sharedServerMu      sync.Mutex
	sharedServerProc    *serverProcess
	sharedServerWorkDir string
	serverLayoutDir     string // Lazily initialized by the serial server tests.
)

func TestMain(m *testing.M) {
	port, err := allocateServerPort()
	if err != nil {
		fmt.Fprintf(os.Stderr, "failed to allocate e2e server port: %v\n", err)
		os.Exit(1)
	}
	serverPort = port

	code := m.Run()
	cleanupSharedServer()
	if serverLayoutDir != "" {
		_ = os.RemoveAll(serverLayoutDir)
	}
	os.Exit(code)
}

func wsURLForWorkspace(workspace string) string {
	u := url.URL{
		Scheme: "ws",
		Host:   fmt.Sprintf("%s:%d", serverHost, serverPort),
		Path:   "/" + workspace,
	}
	return u.String()
}

func startServer(t *testing.T) *serverProcess {
	t.Helper()
	sharedServerMu.Lock()
	defer sharedServerMu.Unlock()

	if sharedServerProc != nil {
		return sharedServerProc
	}

	sharedWorkDir, err := os.MkdirTemp("", "nrc-e2e-shared-")
	if err != nil {
		t.Fatalf("failed to create shared server work dir: %v", err)
	}
	defer func() {
		if sharedServerWorkDir != sharedWorkDir {
			_ = os.RemoveAll(sharedWorkDir)
		}
	}()

	binPath := buildServerBinaryOnce(t)
	prepareServerLayout(t, binPath, sharedWorkDir)
	proc, err := startServerProcessWithEnv(binPath, sharedWorkDir, nil)
	if err != nil {
		t.Fatalf("failed to start shared server: %v", err)
	}

	proc.shared = true
	sharedServerProc = proc
	sharedServerWorkDir = sharedWorkDir

	return sharedServerProc
}

func startServerInWorkDir(t *testing.T, serverWorkDir string) *serverProcess {
	t.Helper()
	return startServerInWorkDirWithEnv(t, serverWorkDir, nil)
}

func startServerInWorkDirWithEnv(t *testing.T, serverWorkDir string, extraEnv map[string]string) *serverProcess {
	t.Helper()

	stopSharedServerIfRunning()

	binPath := buildServerBinaryOnce(t)
	prepareServerLayout(t, binPath, serverWorkDir)
	proc, err := startServerProcessWithEnv(binPath, serverWorkDir, extraEnv)
	if err != nil {
		t.Fatalf("failed to start server in work dir %q: %v", serverWorkDir, err)
	}

	return proc
}

func prepareServerLayout(t *testing.T, binPath, workDir string) {
	t.Helper()
	data := filepath.Join(workDir, "data")
	entries, err := os.ReadDir(data)
	if err != nil && !os.IsNotExist(err) {
		t.Fatalf("read test data directory: %v", err)
	}
	if len(entries) != 0 {
		return // Restarts and recovery tests must see exactly the previous data.
	}
	if err := os.MkdirAll(data, 0o755); err != nil {
		t.Fatal(err)
	}
	template := bootstrapServerLayout(t, binPath)
	if output, err := exec.Command("cp", "-a", "--reflink=never", filepath.Join(template, "data"), workDir).CombinedOutput(); err != nil {
		t.Fatalf("copy server layout: %v\n%s", err, output)
	}
}

func bootstrapServerLayout(t *testing.T, binPath string) string {
	t.Helper()
	if serverLayoutDir != "" {
		return serverLayoutDir
	}
	workDir, err := os.MkdirTemp("", "nrc-e2e-layout-")
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if serverLayoutDir != workDir {
			_ = os.RemoveAll(workDir)
		}
	}()
	proc, err := startServerProcessWithTimeout(binPath, workDir, nil, 90*time.Second)
	if err != nil {
		t.Fatalf("cold server bootstrap: %v", err)
	}
	defer stopServerProcess(proc)
	proc.stopGracefully(t)
	sidecars, err := filepath.Glob(filepath.Join(workDir, "data", "sharded-*", "shard_*", "workspace.sqlite3-*"))
	if err != nil || len(sidecars) != 0 {
		t.Fatalf("bootstrap left SQLite sidecars after shutdown: %v (glob error: %v)", sidecars, err)
	}
	serverLayoutDir = workDir
	return serverLayoutDir
}

func TestSQLiteColdBootstrap(t *testing.T) {
	data := filepath.Join(bootstrapServerLayout(t, buildServerBinaryOnce(t)), "data")
	if _, err := os.Stat(filepath.Join(data, "storage-layout.manifest")); err != nil {
		t.Fatal(err)
	}
	for shard := range 256 {
		path := filepath.Join(data, "sharded-00000000000000000001", fmt.Sprintf("shard_%03d", shard), "workspace.sqlite3")
		if info, err := os.Stat(path); err != nil || info.Size() == 0 {
			t.Fatalf("cold bootstrap did not create shard %d: %v", shard, err)
		}
	}
}

// Raw startup also supports external binaries whose layout may differ.
func startServerProcessWithEnv(binPath, workDir string, extraEnv map[string]string) (*serverProcess, error) {
	return startServerProcessWithTimeout(binPath, workDir, extraEnv, 30*time.Second)
}

func startServerProcessWithTimeout(binPath, workDir string, extraEnv map[string]string, timeout time.Duration) (*serverProcess, error) {
	if err := os.MkdirAll(filepath.Join(workDir, "data"), 0o755); err != nil {
		return nil, fmt.Errorf("failed to initialize test data directory: %w", err)
	}

	cmd := exec.Command(binPath)
	cmd.Dir = workDir
	cmd.Env = append(
		os.Environ(),
		"NRC_JWT_SECRET="+e2eJWTSecret,
		"NRC_BOT_SECRET="+metricsBotSecret,
		fmt.Sprintf("NRC_PORT=%d", serverPort),
	)
	for key, value := range extraEnv {
		cmd.Env = append(cmd.Env, key+"="+value)
	}

	proc := &serverProcess{cmd: cmd}
	cmd.Stdout = &proc.logs
	cmd.Stderr = &proc.logs

	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("failed to start server process: %w", err)
	}

	if err := waitForServerReady(proc.cmd, timeout); err != nil {
		stopServerProcess(proc)
		return nil, fmt.Errorf("server did not become ready: %v\nserver logs:\n%s", err, proc.logs.String())
	}

	return proc, nil
}

func buildServerBinaryOnce(t *testing.T) string {
	t.Helper()

	repoRoot := repoRootFromThisFile(t)
	odinBin := discoverOdinBinary()

	serverBuildOnce.Do(func() {
		buildDir, err := os.MkdirTemp("", "nrc-e2e-bin-")
		if err != nil {
			serverBuildErr = fmt.Errorf("failed to create temp build dir: %w", err)
			return
		}

		serverBuildPath = filepath.Join(buildDir, "nrc-server-e2e")
		buildCmd := exec.Command(odinBin, "build", ".", "-o:speed", "-define:NRC_MESSAGE_SEGMENT_BYTES=128", "-out:"+serverBuildPath)
		buildCmd.Dir = repoRoot
		buildOutput, err := buildCmd.CombinedOutput()
		serverBuildLogs = string(buildOutput)
		if err != nil {
			serverBuildErr = fmt.Errorf("failed to build server with %q: %w", odinBin, err)
		}
	})

	if serverBuildErr != nil {
		t.Fatalf("%v\n%s", serverBuildErr, serverBuildLogs)
	}

	return serverBuildPath
}

func (p *serverProcess) stop(t *testing.T) {
	t.Helper()

	if p != nil && p.shared {
		return
	}

	stopServerProcess(p)
}

func (p *serverProcess) stopGracefully(t *testing.T) {
	t.Helper()
	if p == nil || p.cmd == nil || p.cmd.Process == nil || p.exited {
		return
	}
	if err := p.cmd.Process.Signal(syscall.SIGINT); err != nil {
		t.Fatalf("failed to signal server for graceful stop: %v", err)
	}
	done := make(chan error, 1)
	go func() { done <- p.cmd.Wait() }()
	select {
	case err := <-done:
		p.exited = true
		if err != nil {
			t.Fatalf("server exited unsuccessfully during graceful stop: %v\nlogs:\n%s", err, p.logs.String())
		}
	case <-time.After(5 * time.Second):
		_ = p.cmd.Process.Kill()
		<-done
		p.exited = true
		t.Fatalf("server did not complete graceful stop within 5 seconds\nlogs:\n%s", p.logs.String())
	}
}

func (p *serverProcess) killAndWait(t *testing.T) {
	t.Helper()
	if p == nil || p.cmd == nil || p.cmd.Process == nil || p.exited {
		return
	}
	if err := p.cmd.Process.Kill(); err != nil {
		t.Fatalf("failed to kill server process: %v", err)
	}
	err := p.cmd.Wait()
	p.exited = true
	if err != nil {
		var exitErr *exec.ExitError
		if !errors.As(err, &exitErr) {
			t.Fatalf("failed to wait for killed server process: %v", err)
		}
	}
}

func stopServerProcess(p *serverProcess) {
	if p == nil || p.cmd == nil || p.cmd.Process == nil || p.exited {
		return
	}

	_ = p.cmd.Process.Signal(syscall.SIGINT)

	done := make(chan error, 1)
	go func() {
		done <- p.cmd.Wait()
	}()

	select {
	case <-time.After(5 * time.Second):
		_ = p.cmd.Process.Kill()
		<-done
	case <-done:
	}
	p.exited = true
}

func stopSharedServerIfRunning() {
	sharedServerMu.Lock()
	defer sharedServerMu.Unlock()

	if sharedServerProc != nil {
		stopServerProcess(sharedServerProc)
		sharedServerProc = nil
	}

	if sharedServerWorkDir != "" {
		_ = os.RemoveAll(sharedServerWorkDir)
		sharedServerWorkDir = ""
	}
}

func cleanupSharedServer() {
	stopSharedServerIfRunning()
}

func waitForServerReady(cmd *exec.Cmd, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	lastErr := error(nil)

	for time.Now().Before(deadline) {
		if cmd.ProcessState != nil && cmd.ProcessState.Exited() {
			return fmt.Errorf("server exited early")
		}

		remaining := time.Until(deadline)
		if remaining <= 0 {
			break
		}
		probeTimeout := min(remaining, 500*time.Millisecond)
		if err := probeServerReady(probeTimeout); err == nil {
			return nil
		} else {
			lastErr = err
		}

		time.Sleep(100 * time.Millisecond)
	}

	if lastErr != nil {
		return fmt.Errorf("timeout waiting for websocket server ready: %w", lastErr)
	}
	return fmt.Errorf("timeout waiting for websocket server ready")
}

func probeServerReady(timeout time.Duration) error {
	if timeout <= 0 {
		timeout = 250 * time.Millisecond
	}

	token, err := buildProxyStyleJWT("e2e-ready-probe", time.Now(), "e2e-ready-probe")
	if err != nil {
		return fmt.Errorf("build readiness auth token: %w", err)
	}

	headers := make(http.Header)
	headers.Set("X-NRC-Auth", token)

	dialer := *websocket.DefaultDialer
	dialer.HandshakeTimeout = timeout

	conn, _, err := dialer.Dial(wsURLForWorkspace("e2e-ready-probe"), headers)
	if err != nil {
		return fmt.Errorf("readiness websocket dial: %w", err)
	}
	defer conn.Close()

	if err := conn.SetReadDeadline(time.Now().Add(timeout)); err != nil {
		return fmt.Errorf("set readiness read deadline: %w", err)
	}

	frameType, wireData, err := conn.ReadMessage()
	if err != nil {
		return fmt.Errorf("read readiness websocket message: %w", err)
	}
	if frameType != websocket.BinaryMessage {
		return fmt.Errorf("readiness expected binary frame, got frame type %d", frameType)
	}

	msg, err := protocol.ReadMessage(wireData)
	if err != nil {
		return fmt.Errorf("parse readiness protocol message: %w", err)
	}
	if msg.Opcode != protocol.S_ServerReady {
		return fmt.Errorf("readiness expected opcode %d (ServerReady), got %d", protocol.S_ServerReady, msg.Opcode)
	}

	return nil
}

func repoRootFromThisFile(t *testing.T) string {
	t.Helper()

	_, file, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("failed to resolve current file path")
	}

	root := filepath.Clean(filepath.Join(filepath.Dir(file), "..", ".."))
	if _, err := os.Stat(filepath.Join(root, "server.odin")); err != nil {
		t.Fatalf("failed to validate repo root %q: %v", root, err)
	}

	return root
}

func discoverOdinBinary() string {
	if custom := os.Getenv("NRC_ODIN_BIN"); custom != "" {
		return custom
	}

	const configuredOdinPath = "/home/rene/Code/Odin/odin"
	if _, err := os.Stat(configuredOdinPath); err == nil {
		return configuredOdinPath
	}

	return "odin"
}

func allocateServerPort() (int, error) {
	ln, err := net.Listen("tcp", net.JoinHostPort(serverHost, "0"))
	if err != nil {
		return 0, err
	}
	defer ln.Close()

	address, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		return 0, fmt.Errorf("unexpected listener address %T", ln.Addr())
	}
	return address.Port, nil
}

func isConnClosed(err error) bool {
	if err == nil {
		return false
	}

	return errors.Is(err, net.ErrClosed)
}
