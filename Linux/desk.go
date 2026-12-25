package main

import (
	"errors"
	"fmt"
	"log"
	"math"
	"slices"
	"sort"
	"sync"
	"time"
)

const output = "PORTHOLE"

// Desk owns the virtual screen. The top is an ordinary desktop. Below it is a reserved strip where
// popped-out windows float side by side, so one video stream carries all of them.
type Desk struct {
	mu     sync.Mutex
	hypr   *Hypr
	screen *ScreenRequest
	popped map[string]popped
	homes  map[string]string // The workspace each window came from, kept until the screen goes away.
	showed []string          // What the computer's own screens showed before they were turned off.
	took   bool
}

// Omarchy renumbers workspaces a moment after a monitor comes or goes. This is how long we watch for that.
var settling = 2 * time.Second

type popped struct {
	rect     Rect    // In pixels, measured from the top left of the strip.
	floating bool    // Whether it floated before.
	strayed  *[2]int // Where it was when we last tried to put it back, or nil if it's in its place.
}

func (d *Desk) connect() (*Hypr, error) {
	if d.hypr != nil {
		if _, err := d.hypr.request("j/version"); err == nil {
			return d.hypr, nil
		}
		// Hyprland restarted, and the virtual screen went with it.
		d.hypr, d.screen, d.popped, d.homes, d.showed, d.took = nil, nil, nil, nil, nil, false
	}
	h, err := findHypr()
	d.hypr = h
	return h, err
}

func (r ScreenRequest) check() error {
	if r.Width < 640 || r.Height < 480 || r.Room < 0 || r.Width > 8192 || r.Height+r.Room > 8192 ||
		r.Width%2 != 0 || r.Height%2 != 0 || r.Room%2 != 0 || r.FPS < 10 || r.FPS > 240 || r.Scale < 0.5 || r.Scale > 4 {
		return fmt.Errorf("can't make a screen of %dx%d+%d at %d fps, scale %g", r.Width, r.Height, r.Room, r.FPS, r.Scale)
	}
	return nil
}

// Up makes the virtual screen, or resizes the one that's there.
func (d *Desk) Up(want ScreenRequest) (width, height int, err error) {
	if err := want.check(); err != nil {
		return 0, 0, err
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	h, err := d.connect()
	if err != nil {
		return 0, 0, err
	}
	width, height = want.Width, want.Height+want.Room
	// A headset that reconnects asks again for the windows it still wants out.
	d.returnAll(h)
	if !d.took && want.TakeOver {
		d.sendHome(h, false)
		d.homes = map[string]string{}
	}
	if d.screen != nil && *d.screen == want {
		if all, _ := h.monitors(); asWanted(all, want) {
			return width, height, h.wake(output)
		}
	}
	// Recorded before anything changes, so that Down can undo a failure partway through.
	d.screen = &want
	if d.homes == nil {
		d.homes = map[string]string{}
	}
	if _, there := h.monitor(output); !there {
		if err := h.do("output create headless " + output); err != nil {
			return 0, 0, err
		}
	}
	restored := d.took && !want.TakeOver
	if restored {
		d.giveBack(h) // First, because it makes Hyprland forget the settings below.
	} else if !d.took && want.TakeOver {
		d.remember(h)
	}
	d.took = want.TakeOver
	if err := configure(h, want); err != nil {
		return 0, 0, err
	}
	if !await(func() bool {
		all, _ := h.monitors()
		return asWanted(all, want)
	}) {
		return 0, 0, errors.New("Hyprland didn't make the virtual screen")
	}
	if restored {
		d.settle(h)
	}
	if err := errors.Join(h.wake(output), h.focusMonitor(output)); err != nil {
		log.Print(err)
	}
	log.Printf("screen up: %dx%d with %d for windows, %d fps, scale %g, take over %v", want.Width, want.Height, want.Room, want.FPS, want.Scale, want.TakeOver)
	return width, height, nil
}

// configure sizes the virtual screen and, if asked, turns the computer's own screens off.
// Hyprland holds these settings only in memory.
func configure(h *Hypr, want ScreenRequest) error {
	// Sunshine captures each frame as it's drawn if the screen refreshes faster than the stream.
	// Otherwise it samples on its own clock, and some frames repeat.
	err := h.setMonitor(output, want.Width, want.Height+want.Room, want.FPS*2, want.Scale, int(math.Round(float64(want.Room)/want.Scale)))
	if err != nil || !want.TakeOver {
		return err
	}
	all, err := h.monitors()
	for _, m := range all {
		if m.Name != output && !m.Disabled {
			err = errors.Join(err, h.disableMonitor(m.Name))
		}
	}
	return err
}

// asWanted reports whether the monitors are still the way configure left them.
func asWanted(all []Monitor, want ScreenRequest) bool {
	sized := false
	for _, m := range all {
		if m.Name == output {
			sized = !m.Disabled && m.Width == want.Width && m.Height == want.Height+want.Room
		} else if want.TakeOver && !m.Disabled {
			return false
		}
	}
	return sized
}

// Down puts everything back the way it was.
func (d *Desk) Down() {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.screen == nil {
		return
	}
	if h, err := d.connect(); err == nil {
		d.returnAll(h)
		took := d.took
		if took {
			d.giveBack(h)
		} else {
			d.sendHome(h, false) // First, or Omarchy carries them off with the virtual screen's workspaces.
		}
		if err := h.do("output remove " + output); err != nil {
			log.Print(err)
		}
		if took {
			d.settle(h)
		}
	}
	d.screen, d.homes = nil, nil
	log.Print("screen down")
}

// giveBack turns the computer's own screens on again. They were turned off only in memory,
// so reading the config again restores them.
func (d *Desk) giveBack(h *Hypr) {
	if err := h.do("reload"); err != nil {
		log.Print(err)
	}
	await(func() bool {
		all, _ := h.monitors()
		for _, m := range all {
			if m.Name != output && !m.Disabled {
				return true
			}
		}
		return false
	})
	d.took = false
}

func await(done func() bool) bool {
	for range 40 {
		if done() {
			return true
		}
		time.Sleep(75 * time.Millisecond)
	}
	return false
}

func (d *Desk) returnAll(h *Hypr) {
	for id, p := range d.popped {
		if err := h.settle("address:"+id, p.floating); err != nil {
			log.Print(err)
		}
	}
	d.popped = map[string]popped{}
}

// remember notes where every window is before the computer's own screens go off.
func (d *Desk) remember(h *Hypr) {
	all, _ := h.monitors()
	own := map[int]bool{}
	d.showed = nil
	for _, m := range all {
		if m.Name != output && !m.Disabled {
			own[m.ID] = true
			d.showed = append(d.showed, m.ActiveWorkspace.Name)
		}
	}
	clients, err := h.clients()
	if err != nil {
		log.Print(err)
	}
	for _, c := range clients {
		if own[c.Monitor] {
			d.homes[c.Address] = c.Workspace.Name
		}
	}
}

// settle undoes what Omarchy does to workspaces when the computer's own screens come back.
func (d *Desk) settle(h *Hypr) {
	for end := time.Now().Add(settling); time.Now().Before(end); time.Sleep(settling / 10) {
		d.sendHome(h, true)
	}
	for _, name := range d.showed {
		if err := h.focusWorkspace(name); err != nil {
			log.Print(err)
		}
	}
	d.homes, d.showed = map[string]string{}, nil
}

// sendHome returns windows to the workspaces they came from. Unless everywhere is set, it leaves
// alone those that have already left the virtual screen, since somebody moved them on purpose.
func (d *Desk) sendHome(h *Hypr, everywhere bool) {
	m, there := h.monitor(output)
	clients, err := h.clients()
	if err != nil {
		log.Print(err)
	}
	for _, c := range clients {
		if home, known := d.homes[c.Address]; known && c.Workspace.Name != home && (everywhere || there && c.Monitor == m.ID) {
			if err := h.sendTo("address:"+c.Address, home); err != nil {
				log.Print(err)
			}
		}
	}
}

// PopOut gives a window its own place in the strip. Calling it again resizes the window.
func (d *Desk) PopOut(id string, width, height int) error {
	if _, err := window(id); err != nil {
		return err
	}
	if width < 1 || height < 1 || width > 8192 || height > 8192 {
		return fmt.Errorf("can't make a window %dx%d", width, height)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	h, err := d.connect()
	if err != nil {
		return err
	}
	m, there := h.monitor(output)
	if d.screen == nil || !there {
		return errors.New("There's no virtual screen yet.")
	}
	if d.screen.Room == 0 {
		return errors.New("This screen has no room for separate windows. Turn on Separate windows in Settings and reconnect.")
	}
	now := map[string]Rect{}
	for other, p := range d.popped {
		now[other] = p.rect
	}
	next, ok := arrange(id, width, height, now, d.screen.Width, d.screen.Room)
	if !ok {
		return errors.New("No room left for another window. Return one to the desktop first.")
	}
	if _, out := d.popped[id]; !out {
		all, err := h.clients()
		if err != nil {
			return err
		}
		at := slices.IndexFunc(all, func(c Client) bool { return c.Address == id })
		if at < 0 {
			return errors.New("That window has closed.")
		}
		// Recorded first, so that a failure halfway still gets undone.
		d.popped[id] = popped{floating: all[at].Floating}
		// While the computer's own screens are off, nothing new belongs to them.
		if _, known := d.homes[id]; !known && !d.took {
			d.homes[id] = all[at].Workspace.Name
		}
		if err := h.lift(all[at], m); err != nil {
			return err
		}
	}
	for other, rect := range next {
		p := d.popped[other]
		if p.rect == rect {
			continue
		}
		at := d.place(rect, m)
		if err := h.moveResize("address:"+other, at.X, at.Y, at.W, at.H); err != nil {
			return err
		}
		p.rect = rect
		d.popped[other] = p
	}
	return nil
}

// place turns a spot in the strip into Hyprland's coordinates.
func (d *Desk) place(rect Rect, m Monitor) Rect {
	at := func(v int) int { return int(math.Round(float64(v) / m.Scale)) }
	return Rect{X: m.X + at(rect.X), Y: m.Y + at(d.screen.Height+rect.Y), W: at(rect.W), H: at(rect.H)}
}

// straighten puts popped-out windows back in their places, because Hyprland can leave them behind
// when it moves the virtual screen. It tries once for each wrong position, so a window that won't
// budge isn't pushed forever. It reports whether anything moved.
func (d *Desk) straighten(h *Hypr, m Monitor, clients []Client) (moved bool) {
	for _, c := range clients {
		p, out := d.popped[c.Address]
		if !out || c.Full != 0 {
			continue
		}
		at := d.place(p.rect, m)
		if c.At == [2]int{at.X, at.Y} {
			p.strayed = nil
			d.popped[c.Address] = p
			continue
		}
		if p.strayed != nil && *p.strayed == c.At {
			continue
		}
		p.strayed = &c.At
		d.popped[c.Address] = p
		if err := h.moveResize("address:"+c.Address, at.X, at.Y, at.W, at.H); err != nil {
			log.Print(err)
		}
		moved = true
	}
	return moved
}

// PopIn returns a window to the desktop, on the workspace that's showing, so it lands in view.
func (d *Desk) PopIn(id string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	p, out := d.popped[id]
	if !out {
		return nil
	}
	h, err := d.connect()
	if err != nil {
		return err
	}
	delete(d.popped, id)
	return h.settle("address:"+id, p.floating)
}

func (d *Desk) Focus(id string) error { return d.act(id, (*Hypr).focusWindow) }
func (d *Desk) Close(id string) error { return d.act(id, (*Hypr).closeWindow) }

func (d *Desk) act(id string, action func(*Hypr, string) error) error {
	w, err := window(id)
	if err != nil {
		return err
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	h, err := d.connect()
	if err != nil {
		return err
	}
	return action(h, w)
}

// Scene describes where every window is right now, or returns nil when there's no virtual screen.
func (d *Desk) Scene() (*Scene, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.screen == nil {
		return nil, nil
	}
	h, err := d.connect()
	if err != nil {
		return nil, err
	}
	all, err := h.monitors()
	if err != nil || d.screen == nil {
		return nil, err
	}
	at := slices.IndexFunc(all, func(m Monitor) bool { return m.Name == output })
	if at < 0 {
		return nil, nil
	}
	m := all[at]
	if !asWanted(all, *d.screen) {
		// Reloading Hyprland's config, as changing Omarchy's theme does, undoes the virtual screen's settings.
		log.Print("the screens changed, setting them again")
		return nil, configure(h, *d.screen)
	}
	if !m.Awake {
		// Omarchy's lock screen turns every screen off after five seconds, which would leave the headset black.
		if err := h.wake(output); err != nil {
			log.Print(err)
		}
	}
	clients, err := h.clients()
	if err != nil {
		return nil, err
	}
	open := map[string]bool{}
	for _, c := range clients {
		open[c.Address] = true
	}
	for id := range d.popped {
		if !open[id] {
			delete(d.popped, id)
		}
	}
	if d.straighten(h, m, clients) {
		if clients, err = h.clients(); err != nil {
			return nil, err
		}
	}
	return describe(*d.screen, m, clients, d.popped), nil
}

func describe(screen ScreenRequest, m Monitor, clients []Client, out map[string]popped) *Scene {
	scene := &Scene{
		Desktop: Region{Width: float64(screen.Width), Height: float64(screen.Height)},
		Width:   screen.Width, Height: screen.Height + screen.Room, Windows: []SceneWindow{},
	}
	sort.Slice(clients, func(i, j int) bool { return clients[i].Address < clients[j].Address })
	for _, c := range clients {
		if !c.Mapped || c.Class == "" && c.Title == "" {
			continue
		}
		_, isOut := out[c.Address]
		w := SceneWindow{ID: c.Address, Title: c.Title, App: c.Class, Out: isOut, Focused: c.Focus == 0}
		visible := c.Workspace.Name == m.ActiveWorkspace.Name || c.Workspace.Name == m.SpecialWorkspace.Name || c.Pinned
		if c.Monitor == m.ID && visible && !c.Hidden {
			w.Region = Region{
				X: float64(c.At[0]-m.X) * m.Scale, Y: float64(c.At[1]-m.Y) * m.Scale,
				Width: float64(c.Size[0]) * m.Scale, Height: float64(c.Size[1]) * m.Scale,
			}
		}
		scene.Windows = append(scene.Windows, w)
	}
	return scene
}
