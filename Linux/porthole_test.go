package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"maps"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

func lines(t *testing.T, name string) (all []string) {
	file, err := os.Open(filepath.Join("testdata", name))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	for scan := bufio.NewScanner(file); scan.Scan(); {
		all = append(all, scan.Text())
	}
	return all
}

// canonical sorts keys, so two spellings of the same JSON compare equal.
func canonical(t *testing.T, data []byte) string {
	var value any
	if err := json.Unmarshal(data, &value); err != nil {
		t.Fatal(err)
	}
	out, _ := json.Marshal(value)
	return string(out)
}

func TestCommandsMatchTheApp(t *testing.T) {
	for _, line := range lines(t, "commands.jsonl") {
		var command Command
		strict := json.NewDecoder(strings.NewReader(line))
		strict.DisallowUnknownFields()
		if err := strict.Decode(&command); err != nil {
			t.Fatalf("%s: %v", line, err)
		}
		again, _ := json.Marshal(command)
		if canonical(t, again) != canonical(t, []byte(line)) {
			t.Errorf("%s became %s", line, again)
		}
	}
}

func TestEventsMatchTheApp(t *testing.T) {
	for _, line := range lines(t, "events.jsonl") {
		var event Event
		if err := json.Unmarshal([]byte(line), &event); err != nil {
			t.Fatal(err)
		}
		var sent bytes.Buffer
		if err := writeEvent(&sent, event); err != nil {
			t.Fatal(err)
		}
		if int(binary.BigEndian.Uint32(sent.Bytes())) != sent.Len()-4 {
			t.Error("the length doesn't match")
		}
		kind, body, err := readMessage(&sent)
		if err != nil || kind != kindJSON || canonical(t, body) != canonical(t, []byte(line)) {
			t.Errorf("%s became %s (%v)", line, body, err)
		}
	}
}

func TestHugeMessagesAreRefused(t *testing.T) {
	if _, _, err := readMessage(bytes.NewReader([]byte{0xFF, 0xFF, 0xFF, 0xFF, 0})); err == nil {
		t.Error("accepted a 4 GB message")
	}
}

func checkLayout(t *testing.T, layout map[string]Rect, width, height int) {
	t.Helper()
	for a, r := range layout {
		if r.X < 0 || r.Y < 0 || r.X+r.W > width || r.Y+r.H > height {
			t.Errorf("%s is outside: %+v", a, r)
		}
		for b, other := range layout {
			if a != b && r.overlaps(other) {
				t.Errorf("%s and %s overlap", a, b)
			}
		}
	}
}

func TestArrange(t *testing.T) {
	layout := map[string]Rect{}
	for i, size := range [][2]int{{1600, 900}, {1200, 1400}, {900, 500}, {800, 1000}} {
		next, ok := arrange(fmt.Sprint(i), size[0], size[1], layout, 3840, 1440)
		if !ok {
			t.Fatalf("no room for %v", size)
		}
		checkLayout(t, next, 3840, 1440)
		layout = next
	}
	before := maps.Clone(layout)
	// Shrinking one window must not make the others jump.
	next, _ := arrange("0", 1000, 600, layout, 3840, 1440)
	for _, id := range []string{"1", "2", "3"} {
		if next[id] != before[id] {
			t.Errorf("%s moved for no reason", id)
		}
	}
	if next, ok := arrange("9", 9000, 9000, nil, 3840, 1440); !ok || next["9"].W > 3840 || next["9"].H > 1440 {
		t.Error("an oversized window should shrink to fit")
	}
	if _, ok := arrange("9", 800, 600, map[string]Rect{"0": {0, 0, 3840, 1440}}, 3840, 1440); ok {
		t.Error("found room in a full strip")
	}
}

// fakeHypr answers like Hyprland, in either command language, and remembers what it was told.
type fakeHypr struct {
	mu       sync.Mutex
	lua      bool
	monitors []Monitor
	clients  []Client
	heard    []string
	stubborn bool // Never resizes the virtual screen.
	stiff    bool // Never moves a window.
}

var moves = regexp.MustCompile(`move\(\{ window = "address:(\w+)", x = (-?\d+), y = (-?\d+)|movewindowpixel exact (-?\d+) (-?\d+),address:(\w+)`)
var numbers = regexp.MustCompile(`(\d+)x(\d+)@(\d+)`)

func startFake(t *testing.T, lua bool) *fakeHypr {
	settling = 50 * time.Millisecond
	root, err := os.MkdirTemp("/tmp", "ph") // Socket paths must be short.
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(root) })
	t.Setenv("XDG_RUNTIME_DIR", root)
	dir := filepath.Join(root, "hypr", "sig")
	os.MkdirAll(dir, 0o700)
	os.WriteFile(filepath.Join(dir, "hyprland.lock"), []byte("123\nwayland-7\n"), 0o600)
	f := &fakeHypr{lua: lua, monitors: []Monitor{{ID: 0, Name: "DP-1", Width: 2560, Height: 1440, Scale: 1}}}
	f.monitors[0].ActiveWorkspace.Name = "1"
	f.clients = []Client{{Address: "0xa1", Mapped: true, Class: "Alacritty", Title: "one", Focus: 0}, {Address: "0xb2", Mapped: true, Floating: true, Class: "mpv", Title: "two", Focus: 1, Full: 1}}
	for i := range f.clients {
		f.clients[i].Workspace.Name = "1"
	}
	for name, handle := range map[string]func(net.Conn){".socket.sock": f.answer, ".socket2.sock": func(c net.Conn) { io.Copy(io.Discard, c) }} {
		listener, err := net.Listen("unix", filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { listener.Close() })
		go func() {
			for {
				conn, err := listener.Accept()
				if err != nil {
					return
				}
				go handle(conn)
			}
		}()
	}
	return f
}

func (f *fakeHypr) answer(conn net.Conn) {
	defer conn.Close()
	buffer := make([]byte, 4096)
	n, _ := conn.Read(buffer)
	command := string(buffer[:n])
	f.mu.Lock()
	defer f.mu.Unlock()
	reply := "ok"
	switch {
	case command == "j/version":
		reply = "{}"
	case command == "j/monitors all":
		data, _ := json.Marshal(f.monitors)
		reply = string(data)
	case command == "j/clients":
		data, _ := json.Marshal(f.clients)
		reply = string(data)
	case strings.HasPrefix(command, "eval") && !f.lua:
		reply = "eval is only supported with the lua config manager"
	case regexp.MustCompile(`name:\d+\b`).MatchString(command):
		reply = "No workspace to move to" // Real Hyprland only takes names here, not numbers.
	case strings.HasPrefix(command, "keyword") && f.lua, strings.HasPrefix(command, "dispatch hl.") != f.lua && strings.HasPrefix(command, "dispatch"):
		reply = "invalid"
	default:
		f.heard = append(f.heard, command)
		f.apply(command)
	}
	io.WriteString(conn, reply)
}

func (f *fakeHypr) apply(command string) {
	switch {
	case strings.HasPrefix(command, "output create"):
		m := Monitor{ID: 1, Name: output, Awake: true, Width: 1920, Height: 1080, X: 2560, Scale: 1}
		m.ActiveWorkspace.Name = "11"
		f.monitors = append(f.monitors, m)
	case moves.MatchString(command):
		m := moves.FindStringSubmatch(command)
		x, _ := strconv.Atoi(m[2] + m[4])
		y, _ := strconv.Atoi(m[3] + m[5])
		for i := range f.clients {
			if f.clients[i].Address == m[1]+m[6] && !f.stiff {
				f.clients[i].At = [2]int{x, y}
			}
		}
	case strings.HasPrefix(command, "output remove"):
		f.monitors = f.monitors[:1]
	case strings.Contains(command, "dpms"):
		f.monitors[len(f.monitors)-1].Awake = true
	case strings.Contains(command, "movetoworkspacesilent"), strings.Contains(command, "workspace ="), strings.Contains(command, "monitor =") && strings.Contains(command, "window ="):
		// Popping out sends a window to workspace 11 on the virtual screen. Anything else sends it home to 1.
		for i := range f.clients {
			if c := &f.clients[i]; strings.Contains(command, c.Address) {
				if strings.Contains(command, output) || strings.Contains(command, "silent 11,") {
					c.Workspace.Name, c.Monitor = "11", 1
				} else {
					c.Workspace.Name, c.Monitor = "1", 0
				}
			}
		}
	case command == "reload":
		if f.monitors[0].Disabled {
			f.monitors[0].Disabled = false
			// The returning monitor starts on an empty workspace 1, so Omarchy gives its old windows the next number.
			f.renumber("12", "2", 0)
		}
		if len(f.monitors) > 1 {
			f.monitors[1].Width, f.monitors[1].Height = 1920, 1080
		}
	case strings.Contains(command, "DP-1") && strings.Contains(command, "disable"):
		f.monitors[0].Disabled = true
		f.renumber("1", "12", 1)
	case !f.stubborn && strings.Contains(command, output) && numbers.MatchString(command):
		m := numbers.FindStringSubmatch(command)
		last := &f.monitors[len(f.monitors)-1]
		last.Width, _ = strconv.Atoi(m[1])
		last.Height, _ = strconv.Atoi(m[2])
		last.Scale = 2
	}
}

func (f *fakeHypr) renumber(from, to string, monitor int) {
	for i := range f.clients {
		if c := &f.clients[i]; c.Workspace.Name == from {
			c.Workspace.Name, c.Monitor = to, monitor
		}
	}
}

func (f *fakeHypr) said(part string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return strings.Contains(strings.Join(f.heard, "\n"), part)
}

func TestDesk(t *testing.T) {
	want := ScreenRequest{Width: 3840, Height: 2160, Room: 1440, FPS: 60, Scale: 2, TakeOver: true}
	for _, language := range []struct {
		lua      bool
		expected []string
	}{
		{true, []string{
			`mode = "3840x3600@120"`, `bottom = 720`, `dpms({ monitor = "PORTHOLE", action = "enable" })`, `output = "DP-1", disabled = true`,
			`fullscreen_state({ window = "address:0xb2"`, `float({ window = "address:0xa1", action = "enable" })`,
			`pin({ window = "address:0xa1", action = "enable" })`,
			`resize({ window = "address:0xa1", x = 800, y = 450 })`, `move({ window = "address:0xa1", x = 2560, y = 1080 })`,
			`float({ window = "address:0xa1", action = "disable" })`,
			`move({ window = "address:0xa1", workspace = "1", follow = false })`, "reload", "output remove PORTHOLE"}},
		{false, []string{
			"monitor PORTHOLE,3840x3600@120,auto,2", "addreserved,0,720,0,0", "dpms on PORTHOLE", "monitor DP-1,disable",
			"setfloating address:0xa1", "pin address:0xa1", "movetoworkspacesilent 11,address:0xa1",
			"resizewindowpixel exact 800 450,address:0xa1", "movewindowpixel exact 2560 1080,address:0xa1",
			"settiled address:0xa1", "movetoworkspacesilent 1,address:0xa1", "reload", "output remove PORTHOLE"}},
	} {
		t.Run(fmt.Sprintf("lua=%v", language.lua), func(t *testing.T) {
			f := startFake(t, language.lua)
			d := &Desk{}
			if err := d.PopOut("0xa1", 800, 600); err == nil {
				t.Error("popped out a window with no screen up")
			}
			w, h, err := d.Up(want)
			if err != nil || w != 3840 || h != 3600 {
				t.Fatal(w, h, err)
			}
			if d.hypr.display != "wayland-7" || d.hypr.lua != language.lua {
				t.Errorf("%+v", d.hypr)
			}
			for _, bad := range []string{"", "0xa1\") os.execute(\"x", "active", "0xa1; exit"} {
				if d.PopOut(bad, 800, 600) == nil || d.Close(bad) == nil {
					t.Errorf("accepted window %q", bad)
				}
			}
			if err := d.PopOut("0xa1", 1600, 900); err != nil {
				t.Fatal(err)
			}
			if err := d.PopOut("0xb2", 1000, 800); err != nil {
				t.Fatal(err)
			}
			if err := d.PopIn("0xb2"); err != nil {
				t.Fatal(err)
			}
			if f.said("settiled address:0xb2") || f.said(`"address:0xb2", action = "disable" })`+"\nfloat") {
				t.Error("tiled a window that floated before")
			}
			scene, err := d.Scene()
			if err != nil || len(scene.Windows) != 2 || !scene.Windows[0].Out || scene.Windows[1].Out {
				t.Errorf("%+v %v", scene, err)
			}
			if f.clients[0].Workspace.Name != "11" || f.clients[1].Workspace.Name != "11" {
				t.Error("windows should be on the virtual screen")
			}
			f.mu.Lock()
			f.monitors[1].Awake = false
			f.mu.Unlock()
			d.Scene()
			if !f.monitors[1].Awake {
				t.Error("left the virtual screen asleep while somebody was looking")
			}
			// Changing Omarchy's theme reloads the config, which brings the computer's screen back and forgets ours.
			d.hypr.do("reload")
			d.Scene()
			if f.monitors[1].Height != 3600 || !f.monitors[0].Disabled {
				t.Error("a config reload undid the virtual screen")
			}
			d.Down()
			// Both go home, including the one already returned to the desktop.
			if f.clients[0].Workspace.Name != "1" || f.clients[1].Workspace.Name != "1" {
				t.Error("a window didn't go back to its own workspace")
			}
			for _, part := range language.expected {
				if !f.said(part) {
					t.Errorf("never sent %s", part)
				}
			}
			if f.monitors[0].Disabled || len(f.monitors) != 1 {
				t.Error("the computer's own screen stayed off")
			}
			if scene, _ := d.Scene(); scene != nil {
				t.Error("still describing a screen that's gone")
			}
		})
	}
}

func TestPoppedOutWindowsFollowTheVirtualScreen(t *testing.T) {
	for _, lua := range []bool{true, false} {
		f := startFake(t, lua)
		d := &Desk{}
		if _, _, err := d.Up(ScreenRequest{Width: 3840, Height: 2160, Room: 1440, FPS: 60, Scale: 2}); err != nil {
			t.Fatal(err)
		}
		if err := d.PopOut("0xa1", 1600, 900); err != nil {
			t.Fatal(err)
		}
		region := func() Region {
			t.Helper()
			scene, err := d.Scene()
			if err != nil || scene == nil {
				t.Fatal(scene, err)
			}
			return scene.Windows[0].Region
		}
		home := region()
		if home.X != 0 || home.Y != 2160 {
			t.Fatalf("popped out to %+v", home)
		}
		// The same shift twice, as when the config is reloaded twice.
		for _, x := range []int{0, 2560, 0} {
			f.mu.Lock()
			f.monitors[1].X = x
			f.mu.Unlock()
			if now := region(); now != home {
				t.Errorf("with the screen at %d the window was left at %+v", x, now)
			}
			region()
		}
		// A window that won't move is asked once, not on every look.
		f.mu.Lock()
		f.stiff, f.monitors[1].X = true, 5000
		before := len(f.heard)
		f.mu.Unlock()
		for range 5 {
			region()
		}
		if asked := len(f.heard) - before; asked != 2 { // A resize and a move.
			t.Errorf("asked a window that won't move %d times", asked)
		}
	}
}

func TestWorkspaceReferences(t *testing.T) {
	for name, want := range map[string]string{"1": "1", "12": "12", "mail": "name:mail", "special:notes": "special:notes"} {
		if got := workspace(name); got != want {
			t.Errorf("%s became %s", name, got)
		}
	}
}

func TestTurningTakeOverOffKeepsTheVirtualScreen(t *testing.T) {
	f := startFake(t, true)
	d := &Desk{}
	want := ScreenRequest{Width: 3840, Height: 2160, Room: 1440, FPS: 60, Scale: 2, TakeOver: true}
	d.Up(want)
	want.TakeOver = false
	if _, _, err := d.Up(want); err != nil {
		t.Fatal(err)
	}
	if f.monitors[0].Disabled || f.monitors[1].Height != 3600 {
		t.Errorf("%+v", f.monitors)
	}
	for _, c := range f.clients {
		if c.Workspace.Name != "1" || c.Monitor != 0 {
			t.Errorf("a window ended up on workspace %s", c.Workspace.Name)
		}
	}
	if !f.said(`focus({ workspace = "1" })`) {
		t.Error("the computer's screen isn't showing what it showed before")
	}
}

func TestAWindowMovedOnPurposeStaysThere(t *testing.T) {
	f := startFake(t, true)
	d := &Desk{}
	d.Up(ScreenRequest{Width: 3840, Height: 2160, Room: 1440, FPS: 60, Scale: 2})
	d.PopOut("0xa1", 800, 600)
	d.PopOut("0xb2", 800, 600)
	d.PopIn("0xa1")
	f.mu.Lock()
	f.clients[0].Workspace.Name, f.clients[0].Monitor = "3", 0
	f.mu.Unlock()
	d.Down()
	if f.clients[0].Workspace.Name != "3" || f.clients[1].Workspace.Name != "1" {
		t.Errorf("%+v", f.clients)
	}
}

func TestAFailedStartStillGivesTheScreensBack(t *testing.T) {
	f := startFake(t, true)
	f.stubborn = true
	d := &Desk{}
	if _, _, err := d.Up(ScreenRequest{Width: 3840, Height: 2160, FPS: 60, Scale: 2, TakeOver: true}); err == nil {
		t.Fatal("this should have failed")
	}
	if !f.monitors[0].Disabled {
		t.Fatal("the test needs the computer's screen to be off by now")
	}
	d.Down()
	if f.monitors[0].Disabled || len(f.monitors) != 1 {
		t.Error("the computer's own screen stayed off")
	}
}

func TestScreenLimits(t *testing.T) {
	for _, bad := range []ScreenRequest{{}, {Width: 9000, Height: 2160, FPS: 60, Scale: 1}, {Width: 3841, Height: 2160, FPS: 60, Scale: 1}, {Width: 3840, Height: 2160, FPS: 60}, {Width: 3840, Height: 7000, Room: 2000, FPS: 60, Scale: 1}} {
		if bad.check() == nil {
			t.Errorf("accepted %+v", bad)
		}
	}
}

func TestDescribeUsesVideoPixels(t *testing.T) {
	m := Monitor{ID: 3, X: 1000, Y: 50, Scale: 2}
	m.ActiveWorkspace.Name = "4"
	here := Client{Address: "0x1", Mapped: true, At: [2]int{1010, 60}, Size: [2]int{300, 200}, Class: "a", Monitor: 3}
	here.Workspace.Name = "4"
	away := here
	away.Address, away.Workspace.Name = "0x2", "5"
	scene := describe(ScreenRequest{Width: 3840, Height: 2160, Room: 100}, m, []Client{away, here}, nil)
	if scene.Windows[0].Region != (Region{20, 20, 600, 400}) || scene.Windows[1].Region != (Region{}) || scene.Height != 2260 {
		t.Errorf("%+v", scene)
	}
}

func makeCertificate(t *testing.T, dir, name string) (tls.Certificate, string, string) {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	shape := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: name}, NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, shape, shape, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	private, _ := x509.MarshalPKCS8PrivateKey(key)
	certPath, keyPath := filepath.Join(dir, name+".crt"), filepath.Join(dir, name+".key")
	os.WriteFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600)
	os.WriteFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: private}), 0o600)
	pair, err := tls.LoadX509KeyPair(certPath, keyPath)
	if err != nil {
		t.Fatal(err)
	}
	return pair, certPath, keyPath
}

func TestOnlyPairedDevicesGetIn(t *testing.T) {
	dir := t.TempDir()
	_, hostCert, hostKey := makeCertificate(t, dir, "host")
	friend, friendPath, _ := makeCertificate(t, dir, "friend")
	stranger, strangerPath, _ := makeCertificate(t, dir, "stranger")
	friendPEM, _ := os.ReadFile(friendPath)
	strangerPEM, _ := os.ReadFile(strangerPath)
	state, _ := json.Marshal(map[string]any{"root": map[string]any{"named_devices": []any{
		map[string]any{"cert": string(friendPEM), "enabled": "true"},
		map[string]any{"cert": string(strangerPEM), "enabled": "false"},
	}}})
	config := tlsConfig(hostCert, hostKey, func() ([][]byte, error) { return certificatesIn(state) })
	try := func(certificates ...tls.Certificate) error {
		a, b := net.Pipe()
		defer a.Close()
		defer b.Close()
		// Keeps reading after its handshake, or the server's refusal has nowhere to go.
		go io.Copy(io.Discard, tls.Client(b, &tls.Config{InsecureSkipVerify: true, Certificates: certificates}))
		a.SetDeadline(time.Now().Add(5 * time.Second))
		return tls.Server(a, config).Handshake()
	}
	if err := try(friend); err != nil {
		t.Error("turned away a paired headset:", err)
	}
	if try(stranger) == nil {
		t.Error("let in a device that was switched off")
	}
	if try() == nil {
		t.Error("let in a device with no certificate")
	}
}

func TestSession(t *testing.T) {
	startFake(t, true)
	server := &Server{}
	here, there := net.Pipe()
	defer here.Close()
	go server.serve(t.Context(), &link{Conn: there})
	command, _ := json.Marshal(Command{Op: "screen", Screen: &ScreenRequest{Width: 1920, Height: 1080, FPS: 60, Scale: 1}})
	message := append(binary.BigEndian.AppendUint32(nil, uint32(len(command)+1)), kindJSON)
	go here.Write(append(message, command...))
	seen := map[string]Event{}
	here.SetDeadline(time.Now().Add(5 * time.Second))
	for len(seen) < 2 {
		_, body, err := readMessage(here)
		if err != nil {
			t.Fatal(err, seen)
		}
		var event Event
		json.Unmarshal(body, &event)
		seen[event.Op] = event
	}
	if seen["ready"].Width != 1920 || !reflect.DeepEqual(seen["scene"].Scene.Desktop, Region{0, 0, 1920, 1080}) {
		t.Errorf("%+v", seen)
	}
	server.desk.Down()
}

func TestOpeningOnAnotherDeviceTellsTheFirst(t *testing.T) {
	server := &Server{}
	phone, phoneLink := net.Pipe()
	headset, headsetLink := net.Pipe()
	defer phone.Close()
	defer headset.Close()
	first, second := &link{Conn: headsetLink}, &link{Conn: phoneLink}
	server.take(first)
	server.take(second)
	headset.SetDeadline(time.Now().Add(5 * time.Second))
	_, body, err := readMessage(headset)
	if err != nil || string(body) != `{"op":"moved"}` {
		t.Errorf("the first device heard %q (%v)", body, err)
	}
	if _, _, err := readMessage(headset); err != io.EOF {
		t.Error("the first device is still connected:", err)
	}
	server.release(first)
	if server.active != second || server.leave != nil {
		t.Error("the first device leaving disturbed the second")
	}
}
