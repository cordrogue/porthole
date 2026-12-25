package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// Porthole runs its own copy of Sunshine, with its own settings, pairings and ports, so a Sunshine
// already set up for games keeps working. Sunshine derives its other ports from this one.
const (
	basePort   = 46989
	webPort    = basePort + 1
	helperPort = 46980
)

var (
	tcpPorts = []int{helperPort, basePort - 5, basePort, basePort + 21}
	udpPorts = []int{basePort + 9, basePort + 10, basePort + 11}
)

func configDir() string {
	base, err := os.UserConfigDir()
	if err != nil {
		log.Fatal(err)
	}
	return filepath.Join(base, "porthole")
}

func inConfig(name string) string { return filepath.Join(configDir(), name) }

func sunshineConfig(host string) string {
	settings := [][2]string{
		{"sunshine_name", host},
		{"port", fmt.Sprint(basePort)},
		{"output_name", output},
		{"capture", "wlr"},
		{"file_apps", inConfig("apps.json")},
		{"credentials_file", inConfig("sunshine_state.json")},
		{"file_state", inConfig("sunshine_state.json")},
		{"log_path", inConfig("sunshine.log")},
		{"pkey", inConfig("key.pem")},
		{"cert", inConfig("cert.pem")},
		{"origin_web_ui_allowed", "pc"},
		{"upnp", "disabled"},
		{"system_tray", "disabled"},
		{"controller", "disabled"},
		// Encrypt when the headset asks. It does, except over Tailscale, which has already encrypted everything.
		{"lan_encryption_mode", "1"},
		{"wan_encryption_mode", "1"},
		{"nvenc_preset", "1"},
	}
	var out strings.Builder
	for _, s := range settings {
		fmt.Fprintf(&out, "%s = %s\n", s[0], s[1])
	}
	return out.String()
}

func writeConfig() error {
	if err := os.MkdirAll(configDir(), 0o700); err != nil {
		return err
	}
	host, _ := os.Hostname()
	if err := os.WriteFile(inConfig("sunshine.conf"), []byte(sunshineConfig(host)), 0o600); err != nil {
		return err
	}
	if err := os.WriteFile(inConfig("apps.json"), []byte(`{"env":{},"apps":[{"name":"Desktop"}]}`+"\n"), 0o600); err != nil {
		return err
	}
	if _, err := os.Stat(inConfig("web-password")); err == nil {
		return nil
	}
	// Only this helper uses Sunshine's web page, so the password is random and stays in this folder.
	var secret [24]byte
	rand.Read(secret[:])
	password := hex.EncodeToString(secret[:])
	if reply, err := exec.Command("sunshine", inConfig("sunshine.conf"), "--creds", "porthole", password).CombinedOutput(); err != nil {
		return fmt.Errorf("setting Sunshine's password: %w\n%s", err, reply)
	}
	return os.WriteFile(inConfig("web-password"), []byte(password), 0o600)
}

// runSunshine keeps Sunshine going until the context ends.
func runSunshine(ctx context.Context, environment func() []string) {
	for ctx.Err() == nil {
		// Sunshine looks for a desktop once, when it starts.
		desktop := environment()
		if desktop == nil {
			pause(ctx, time.Second)
			continue
		}
		started := time.Now()
		command := exec.CommandContext(ctx, "sunshine", inConfig("sunshine.conf"))
		command.Env = append(os.Environ(), desktop...)
		command.Cancel = func() error { return command.Process.Signal(os.Interrupt) }
		command.WaitDelay = 5 * time.Second
		err := command.Run()
		if ctx.Err() != nil {
			return
		}
		log.Printf("Sunshine stopped after %s: %v. Its log is %s", time.Since(started).Round(time.Second), err, inConfig("sunshine.log"))
		pause(ctx, 3*time.Second)
	}
}

func pause(ctx context.Context, duration time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(duration):
	}
}

func readCertificate(path string) (*x509.Certificate, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	block, _ := pem.Decode(data)
	if block == nil {
		return nil, fmt.Errorf("%s holds no certificate", path)
	}
	return x509.ParseCertificate(block.Bytes)
}

// pairedCertificates lists every device paired with Porthole's Sunshine.
func pairedCertificates() ([][]byte, error) {
	data, err := os.ReadFile(inConfig("sunshine_state.json"))
	if err != nil {
		return nil, err
	}
	return certificatesIn(data)
}

// certificatesIn finds certificates anywhere in Sunshine's state, because the layout differs
// between versions. A device switched off in Sunshine doesn't count.
func certificatesIn(state []byte) (found [][]byte, err error) {
	var root any
	if err := json.Unmarshal(state, &root); err != nil {
		return nil, err
	}
	var walk func(any)
	walk = func(node any) {
		switch node := node.(type) {
		case map[string]any:
			if on, set := node["enabled"]; set && (on == false || on == "false") {
				return
			}
			for _, child := range node {
				walk(child)
			}
		case []any:
			for _, child := range node {
				walk(child)
			}
		case string:
			if block, _ := pem.Decode([]byte(node)); block != nil && block.Type == "CERTIFICATE" {
				found = append(found, block.Bytes)
			}
		}
	}
	walk(root)
	return found, nil
}

var pinPattern = regexp.MustCompile(`^[0-9]{4}$`)

// approve passes the PIN shown on the headset to Sunshine.
func approve(pin string) error {
	if !pinPattern.MatchString(pin) {
		return errors.New("The PIN is the four digits shown on the headset.")
	}
	password, err := os.ReadFile(inConfig("web-password"))
	if err != nil {
		return errors.New("Porthole isn't set up here yet. Run: porthole setup")
	}
	own, err := readCertificate(inConfig("cert.pem"))
	if err != nil {
		return err
	}
	web := &http.Client{Timeout: 10 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{
		// The certificate is self-signed, so compare it with the file instead of checking an authority.
		InsecureSkipVerify: true,
		VerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {
			if len(raw) == 0 || !bytes.Equal(raw[0], own.Raw) {
				return errors.New("something else is using Porthole's port")
			}
			return nil
		},
	}}}
	call := func(method string, body any) (int, map[string]any, error) {
		data, _ := json.Marshal(body)
		request, err := http.NewRequest(method, fmt.Sprintf("https://127.0.0.1:%d/api/pin", webPort), bytes.NewReader(data))
		if err != nil {
			return 0, nil, err
		}
		request.SetBasicAuth("porthole", string(password))
		request.Header.Set("Content-Type", "application/json")
		reply, err := web.Do(request)
		if err != nil {
			return 0, nil, err
		}
		defer reply.Body.Close()
		var out map[string]any
		data, _ = io.ReadAll(reply.Body)
		json.Unmarshal(data, &out)
		return reply.StatusCode, out, nil
	}

	message := map[string]any{"pin": pin, "name": "Vision Pro"}
	// Newer versions list who is waiting and want to know which one is meant. Older ones have no list.
	status, waiting, err := call("GET", nil)
	if err != nil {
		return err
	}
	if list, ok := waiting["pairings"].([]any); status == 200 && ok {
		if len(list) == 0 {
			return errors.New("No headset is waiting to pair. Start pairing in Porthole on the headset first.")
		}
		if len(list) > 1 {
			return errors.New("More than one device is asking to pair. Cancel the others and try again.")
		}
		if entry, ok := list[0].(map[string]any); ok {
			message["pairing_id"] = entry["id"]
			fmt.Printf("Pairing with %v at %v\n", entry["name"], entry["address"])
		}
	}
	status, reply, err := call("POST", message)
	if err != nil {
		return err
	}
	if ok := reply["status"]; status != 200 || ok != true && ok != "true" {
		return fmt.Errorf("Sunshine turned the PIN down (%d %v). Try again with a new one.", status, reply)
	}
	return nil
}
