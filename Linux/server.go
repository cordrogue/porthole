package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"reflect"
	"strings"
	"sync"
	"time"
)

// How long the virtual screen outlives a dropped connection, so a Wi-Fi blink doesn't rearrange the desktop.
const linger = 2 * time.Minute

type Server struct {
	desk       Desk
	microphone Microphone

	mu     sync.Mutex
	active *link
	leave  *time.Timer
}

// link is one device's connection.
type link struct {
	net.Conn
	writing sync.Mutex
}

func (l *link) send(event Event, within time.Duration) error {
	l.writing.Lock()
	defer l.writing.Unlock()
	l.SetWriteDeadline(time.Now().Add(within))
	return writeEvent(l, event)
}

// environment lets programs started here find the desktop. It's empty while there isn't one.
func (s *Server) environment() []string {
	s.desk.mu.Lock()
	defer s.desk.mu.Unlock()
	h, err := s.desk.connect()
	if err != nil {
		return nil
	}
	return []string{"XDG_RUNTIME_DIR=" + runtimeDir(), "WAYLAND_DISPLAY=" + h.display,
		"HYPRLAND_INSTANCE_SIGNATURE=" + h.dir[strings.LastIndex(h.dir, "/")+1:]}
}

// trust accepts exactly the devices paired with Sunshine. There's no second pairing.
func trust(paired func() ([][]byte, error)) func([][]byte, [][]*x509.Certificate) error {
	return func(raw [][]byte, _ [][]*x509.Certificate) error {
		known, err := paired()
		if err != nil {
			return err
		}
		for _, certificate := range known {
			if len(raw) > 0 && bytes.Equal(raw[0], certificate) {
				return nil
			}
		}
		return errors.New("this device isn't paired")
	}
}

func tlsConfig(certificate, key string, paired func() ([][]byte, error)) *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS12,
		ClientAuth: tls.RequireAnyClientCert,
		// Read each time, because Sunshine writes these files the first time it runs.
		GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			pair, err := tls.LoadX509KeyPair(certificate, key)
			return &pair, err
		},
		VerifyPeerCertificate: trust(paired),
		// A resumed session skips the check above, so unpairing would not take effect.
		SessionTicketsDisabled: true,
	}
}

func (s *Server) listen(ctx context.Context) error {
	listener, err := tls.Listen("tcp", fmt.Sprintf(":%d", helperPort), tlsConfig(inConfig("cert.pem"), inConfig("key.pem"), pairedCertificates))
	if err != nil {
		return err
	}
	context.AfterFunc(ctx, func() { listener.Close() })
	for {
		conn, err := listener.Accept()
		if ctx.Err() != nil {
			return nil
		}
		if err != nil {
			return err
		}
		go s.greet(ctx, conn.(*tls.Conn))
	}
}

func (s *Server) greet(ctx context.Context, conn *tls.Conn) {
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	if err := conn.HandshakeContext(ctx); err != nil {
		log.Printf("turned away %s: %v", conn.RemoteAddr(), err)
		return
	}
	conn.SetDeadline(time.Time{})
	device := &link{Conn: conn}
	s.take(device)
	log.Printf("device connected from %s", conn.RemoteAddr())
	s.serve(ctx, device)
	s.release(device)
	log.Printf("device disconnected from %s", conn.RemoteAddr())
}

// take makes device the one connection that counts. The newest wins, so the desktop follows the person
// from one device to another. The older one is told, or it would try to reconnect and take it back.
func (s *Server) take(device *link) {
	s.mu.Lock()
	older := s.active
	s.active = device
	if s.leave != nil {
		s.leave.Stop()
	}
	if older != nil {
		// Whatever the older device was doing with the microphone ends with it.
		s.microphone.Stop()
	}
	s.mu.Unlock()
	if older != nil {
		go func() {
			older.send(Event{Op: "moved"}, time.Second) // It may be long gone, so an error here means nothing.
			older.Close()
		}()
	}
}

func (s *Server) release(device *link) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.active != device {
		return
	}
	s.active = nil
	s.microphone.Stop()
	s.leave = time.AfterFunc(linger, func() {
		s.mu.Lock()
		gone := s.active == nil
		s.mu.Unlock()
		if gone {
			s.desk.Down()
		}
	})
}

func (s *Server) serve(ctx context.Context, conn *link) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	context.AfterFunc(ctx, func() { conn.Close() })

	send := func(event Event) {
		if conn.send(event, 5*time.Second) != nil {
			cancel()
		}
	}
	changed := make(chan struct{}, 1)
	nudge := func() {
		select {
		case changed <- struct{}{}:
		default:
		}
	}
	go s.publish(ctx, changed, send)
	go s.follow(ctx, nudge)

	for {
		kind, body, err := readMessage(conn)
		if err != nil {
			return
		}
		if kind == kindSound {
			s.microphone.Write(body)
			continue
		}
		var command Command
		if kind != kindJSON || json.Unmarshal(body, &command) != nil {
			continue
		}
		if err := s.run(command, send); err != nil {
			log.Printf("%s: %v", command.Op, err)
			send(Event{Op: "problem", Text: err.Error()})
		}
		nudge()
	}
}

func (s *Server) run(c Command, send func(Event)) error {
	switch c.Op {
	case "screen":
		if c.Screen == nil {
			return errors.New("no screen size given")
		}
		width, height, err := s.desk.Up(*c.Screen)
		if err != nil {
			return err
		}
		send(Event{Op: "ready", Width: width, Height: height})
		return nil
	case "text":
		return typeText(c.Text, s.environment())
	case "popout", "resize":
		return s.desk.PopOut(c.Window, c.Width, c.Height)
	case "popin":
		return s.desk.PopIn(c.Window)
	case "focus":
		return s.desk.Focus(c.Window)
	case "close":
		return s.desk.Close(c.Window)
	case "microphone":
		if c.On {
			return s.microphone.Start()
		}
		s.microphone.Stop()
		return nil
	case "log":
		log.Print(strings.ReplaceAll(c.Text, "\n", " "))
		return nil
	}
	return nil // Something a newer app knows and this doesn't.
}

// publish sends the scene whenever it differs from the last one sent. Hyprland announces most changes
// but not a window being resized, so it also looks four times a second.
func (s *Server) publish(ctx context.Context, changed <-chan struct{}, send func(Event)) {
	var last *Scene
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-changed:
			time.Sleep(15 * time.Millisecond) // One action causes several events.
		case <-tick.C:
		}
		scene, err := s.desk.Scene()
		if err == nil && scene != nil && !reflect.DeepEqual(scene, last) {
			send(Event{Op: "scene", Scene: scene})
			last = scene
		}
	}
}

func (s *Server) follow(ctx context.Context, nudge func()) {
	for ctx.Err() == nil {
		s.desk.mu.Lock()
		h, err := s.desk.connect()
		s.desk.mu.Unlock()
		if err == nil {
			h.watch(nudge)
		}
		pause(ctx, time.Second)
	}
}
