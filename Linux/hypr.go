package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Hypr talks to the running Hyprland. Current versions take Lua and older ones take their own
// command language, so each action knows both.
type Hypr struct {
	dir     string
	lua     bool
	display string // The Wayland display, for programs started from here.
}

type Monitor struct {
	ID              int     `json:"id"`
	Name            string  `json:"name"`
	Width           int     `json:"width"`
	Height          int     `json:"height"`
	RefreshRate     float64 `json:"refreshRate"`
	X               int     `json:"x"`
	Y               int     `json:"y"`
	Scale           float64 `json:"scale"`
	Disabled        bool    `json:"disabled"`
	Awake           bool    `json:"dpmsStatus"`
	ActiveWorkspace struct {
		Name string `json:"name"`
	} `json:"activeWorkspace"`
	SpecialWorkspace struct {
		Name string `json:"name"`
	} `json:"specialWorkspace"`
}

type Client struct {
	Address   string `json:"address"`
	Mapped    bool   `json:"mapped"`
	Hidden    bool   `json:"hidden"`
	At        [2]int `json:"at"`
	Size      [2]int `json:"size"`
	Workspace struct {
		Name string `json:"name"`
	} `json:"workspace"`
	Floating bool   `json:"floating"`
	Monitor  int    `json:"monitor"`
	Class    string `json:"class"`
	Title    string `json:"title"`
	Pinned   bool   `json:"pinned"`
	Full     int    `json:"fullscreen"`
	Focus    int    `json:"focusHistoryID"`
}

// findHypr picks the Hyprland that answers, since a crash can leave an old folder behind.
func findHypr() (*Hypr, error) {
	folders, _ := filepath.Glob(filepath.Join(runtimeDir(), "hypr", "*"))
	for _, folder := range folders {
		h := &Hypr{dir: folder}
		if _, err := h.request("j/version"); err != nil {
			continue
		}
		reply, err := h.request("eval return")
		h.lua = err == nil && strings.HasPrefix(reply, "ok")
		if lock, err := os.ReadFile(filepath.Join(folder, "hyprland.lock")); err == nil {
			if lines := strings.Split(string(lock), "\n"); len(lines) > 1 {
				h.display = strings.TrimSpace(lines[1])
			}
		}
		return h, nil
	}
	return nil, errors.New("Hyprland isn't running")
}

func runtimeDir() string {
	if dir := os.Getenv("XDG_RUNTIME_DIR"); dir != "" {
		return dir
	}
	return fmt.Sprintf("/run/user/%d", os.Getuid())
}

func (h *Hypr) request(command string) (string, error) {
	conn, err := net.DialTimeout("unix", filepath.Join(h.dir, ".socket.sock"), 2*time.Second)
	if err != nil {
		return "", err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err := io.WriteString(conn, command); err != nil {
		return "", err
	}
	reply, err := io.ReadAll(conn)
	return string(reply), err
}

// do runs a command that should answer "ok".
func (h *Hypr) do(command string) error {
	reply, err := h.request(command)
	if err == nil && !strings.HasPrefix(strings.TrimSpace(reply), "ok") {
		err = fmt.Errorf("Hyprland refused %q: %s", command, strings.TrimSpace(reply))
	}
	return err
}

func (h *Hypr) query(what string, into any) error {
	reply, err := h.request("j/" + what)
	if err != nil {
		return err
	}
	return json.Unmarshal([]byte(reply), into)
}

func (h *Hypr) monitors() (all []Monitor, err error) { return all, h.query("monitors all", &all) }
func (h *Hypr) clients() (all []Client, err error)   { return all, h.query("clients", &all) }

func (h *Hypr) monitor(name string) (Monitor, bool) {
	all, _ := h.monitors()
	for _, m := range all {
		if m.Name == name && !m.Disabled {
			return m, true
		}
	}
	return Monitor{}, false
}

func (h *Hypr) dispatch(lua, legacy string) error {
	if h.lua {
		return h.do("dispatch " + lua)
	}
	return h.do("dispatch " + legacy)
}

// setMonitor sizes an output. room is in layout units, which is pixels divided by scale.
func (h *Hypr) setMonitor(name string, w, height, hz int, scale float64, room int) error {
	mode := fmt.Sprintf("%dx%d@%d", w, height, hz)
	if h.lua {
		return h.do(fmt.Sprintf("eval hl.monitor({ output = %q, mode = %q, position = \"auto\", scale = %g, reserved_area = { top = 0, bottom = %d, left = 0, right = 0 } })", name, mode, scale, room))
	}
	if err := h.do(fmt.Sprintf("keyword monitor %s,%s,auto,%g", name, mode, scale)); err != nil {
		return err
	}
	return h.do(fmt.Sprintf("keyword monitor %s,addreserved,0,%d,0,0", name, room))
}

func (h *Hypr) disableMonitor(name string) error {
	if h.lua {
		return h.do(fmt.Sprintf("eval hl.monitor({ output = %q, disabled = true })", name))
	}
	return h.do("keyword monitor " + name + ",disable")
}

// wake turns an output's picture on. A computer that has gone to sleep gives new outputs a black one.
func (h *Hypr) wake(name string) error {
	return h.dispatch(fmt.Sprintf("hl.dsp.dpms({ monitor = %q, action = \"enable\" })", name), "dpms on "+name)
}

func (h *Hypr) focusMonitor(name string) error {
	return h.dispatch(fmt.Sprintf("hl.dsp.focus({ monitor = %q })", name), "focusmonitor "+name)
}

func (h *Hypr) focusWorkspace(name string) error {
	return h.dispatch(fmt.Sprintf("hl.dsp.focus({ workspace = %q })", workspace(name)), "workspace "+workspace(name))
}

var addressPattern = regexp.MustCompile(`^0x[0-9a-f]{1,16}$`)

// window checks an address from the network before it goes into a command.
func window(address string) (string, error) {
	if !addressPattern.MatchString(address) {
		return "", fmt.Errorf("not a window: %q", address)
	}
	return "address:" + address, nil
}

func (h *Hypr) focusWindow(w string) error {
	return h.dispatch(fmt.Sprintf("hl.dsp.focus({ window = %q })", w), "focuswindow "+w)
}

func (h *Hypr) closeWindow(w string) error {
	return h.dispatch(fmt.Sprintf("hl.dsp.window.close({ window = %q })", w), "closewindow "+w)
}

func (h *Hypr) moveResize(w string, x, y, width, height int) error {
	return errors.Join(
		h.dispatch(fmt.Sprintf("hl.dsp.window.resize({ window = %q, x = %d, y = %d })", w, width, height), fmt.Sprintf("resizewindowpixel exact %d %d,%s", width, height, w)),
		h.dispatch(fmt.Sprintf("hl.dsp.window.move({ window = %q, x = %d, y = %d })", w, x, y), fmt.Sprintf("movewindowpixel exact %d %d,%s", x, y, w)))
}

// lift floats a window on every workspace of the given monitor, with square corners and no
// animation, so its picture fills the headset window exactly.
func (h *Hypr) lift(c Client, on Monitor) error {
	w := "address:" + c.Address
	if c.Full != 0 {
		// The older command only acts on the focused window.
		h.focusWindow(w)
		h.dispatch(fmt.Sprintf("hl.dsp.window.fullscreen_state({ window = %q, internal = 0, client = 0 })", w), "fullscreenstate 0 0")
	}
	if !c.Floating {
		if err := h.dispatch(fmt.Sprintf("hl.dsp.window.float({ window = %q, action = \"enable\" })", w), "setfloating "+w); err != nil {
			return err
		}
	}
	err := h.dispatch(fmt.Sprintf("hl.dsp.window.move({ window = %q, monitor = %q, follow = false })", w, on.Name),
		fmt.Sprintf("movetoworkspacesilent %s,%s", workspace(on.ActiveWorkspace.Name), w))
	if err != nil {
		return err
	}
	h.decorate(w, true)
	if c.Pinned {
		return nil // The older command is a toggle.
	}
	return h.dispatch(fmt.Sprintf("hl.dsp.window.pin({ window = %q, action = \"enable\" })", w), "pin "+w)
}

// workspace refers to a workspace by its name. Hyprland wants numbers bare and other names marked.
func workspace(name string) string {
	if _, err := strconv.Atoi(name); err == nil || strings.HasPrefix(name, "special") {
		return name
	}
	return "name:" + name
}

// sendTo moves a window to a workspace without following it there.
func (h *Hypr) sendTo(w, name string) error {
	return h.dispatch(fmt.Sprintf("hl.dsp.window.move({ window = %q, workspace = %q, follow = false })", w, workspace(name)),
		fmt.Sprintf("movetoworkspacesilent %s,%s", workspace(name), w))
}

func (h *Hypr) settle(w string, floating bool) error {
	err := h.dispatch(fmt.Sprintf("hl.dsp.window.pin({ window = %q, action = \"disable\" })", w), "pin "+w)
	h.decorate(w, false)
	if !floating {
		err = errors.Join(err, h.dispatch(fmt.Sprintf("hl.dsp.window.float({ window = %q, action = \"disable\" })", w), "settiled "+w))
	}
	return err
}

// decorate is cosmetic, and property names differ between versions, so failures don't matter.
func (h *Hypr) decorate(w string, plain bool) {
	for _, prop := range []struct{ name, plain string }{{"rounding", "0"}, {"border_size", "0"}, {"no_shadow", "1"}, {"no_anim", "1"}} {
		value := prop.plain
		if !plain {
			value = "unset"
		}
		h.dispatch(fmt.Sprintf("hl.dsp.window.set_prop({ window = %q, prop = %q, value = %q })", w, prop.name, value), fmt.Sprintf("setprop %s %s %s", w, prop.name, value))
	}
}

// watch calls changed for each event until Hyprland goes away.
func (h *Hypr) watch(changed func()) error {
	conn, err := net.Dial("unix", filepath.Join(h.dir, ".socket2.sock"))
	if err != nil {
		return err
	}
	defer conn.Close()
	lines := bufio.NewScanner(conn)
	for lines.Scan() {
		changed()
	}
	return errors.New("Hyprland closed")
}
