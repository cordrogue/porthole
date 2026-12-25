package main

import (
	"bytes"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

// typeText enters text in the focused window. wtype sends each character as itself,
// so it works in any language and with any keyboard layout.
func typeText(text string, environment []string) error {
	if text == "" {
		return nil
	}
	if _, err := exec.LookPath("wtype"); err != nil {
		return errors.New("Typing needs wtype. Install it with: sudo pacman -S wtype")
	}
	// Through standard input, because other users can read a program's arguments.
	command := exec.Command("wtype", "-")
	command.Env = append(os.Environ(), environment...)
	command.Stdin = strings.NewReader(text)
	if reply, err := command.CombinedOutput(); err != nil {
		return fmt.Errorf("typing failed: %w %s", err, bytes.TrimSpace(reply))
	}
	return nil
}

// Microphone makes the headset's microphone an input on this computer.
type Microphone struct {
	mu       sync.Mutex
	pipe     *os.File
	module   string
	previous string
	heard    time.Time
}

const microphoneName = "porthole_microphone"

func pactl(arguments ...string) (string, error) {
	reply, err := exec.Command("pactl", arguments...).CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("pactl %s: %w %s", arguments[0], err, bytes.TrimSpace(reply))
	}
	return strings.TrimSpace(string(reply)), nil
}

func (m *Microphone) Start() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pipe != nil {
		return nil
	}
	path := filepath.Join(runtimeDir(), microphoneName)
	module, err := pactl("load-module", "module-pipe-source", "source_name="+microphoneName, "file="+path,
		"format=s16le", "rate=48000", "channels=1", "source_properties=device.description=Vision-Pro")
	if err != nil {
		return err
	}
	// Opening for reading as well means it never blocks waiting for the other end.
	pipe, err := os.OpenFile(path, os.O_RDWR|syscall.O_NONBLOCK, 0)
	if err != nil {
		pactl("unload-module", module)
		return err
	}
	shortenPipe(pipe)
	m.pipe, m.module = pipe, module
	m.previous, _ = pactl("get-default-source")
	if _, err := pactl("set-default-source", microphoneName); err != nil {
		log.Print(err)
	}
	return nil
}

// Write drops sound that doesn't fit, so a slow reader hears a skip and not a growing delay.
func (m *Microphone) Write(sound []byte) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pipe != nil {
		// Start with 40 ms of silence, so sound that arrives unevenly doesn't leave gaps.
		if time.Since(m.heard) > 250*time.Millisecond {
			sound = append(make([]byte, 48*2*40), sound...)
		}
		m.heard = time.Now()
		if raw, err := m.pipe.SyscallConn(); err == nil {
			raw.Write(func(fd uintptr) bool { syscall.Write(int(fd), sound); return true })
		}
	}
}

func (m *Microphone) Stop() {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pipe == nil {
		return
	}
	if m.previous != "" && m.previous != microphoneName {
		pactl("set-default-source", m.previous)
	}
	m.pipe.Close()
	pactl("unload-module", m.module)
	m.pipe = nil
}
