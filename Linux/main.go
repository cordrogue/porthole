// Command porthole is the Linux side of the Porthole app for Apple Vision Pro.
// It makes a virtual screen in Hyprland, runs Sunshine to stream it, and moves windows on request.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
)

const usage = `porthole setup         Install and start Porthole for this user
porthole setup --lan   Also open the firewall to devices that aren't on Tailscale
porthole pair <PIN>    Approve the headset showing this PIN
porthole status        Check that everything Porthole needs is here
porthole restore       Turn this computer's own screens back on
porthole serve         Run in the foreground (the background service does this)
`

func main() {
	log.SetFlags(0)
	arguments := os.Args[1:]
	if len(arguments) == 0 {
		fmt.Print(usage)
		return
	}
	var err error
	switch arguments[0] {
	case "setup":
		err = setup(len(arguments) > 1 && arguments[1] == "--lan")
	case "pair":
		if len(arguments) != 2 {
			err = errors.New("Usage: porthole pair <PIN>")
		} else if err = approve(arguments[1]); err == nil {
			fmt.Println("Paired. The headset can connect now.")
		}
	case "status":
		err = status()
	case "restore":
		err = restore()
	case "serve":
		err = serve()
	default:
		fmt.Print(usage)
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func serve() error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := writeConfig(); err != nil {
		return err
	}
	server := &Server{}
	done := make(chan struct{})
	go func() { runSunshine(ctx, server.environment); close(done) }()
	log.Printf("listening on %d, Sunshine on %d", helperPort, basePort)
	err := server.listen(ctx)
	stop()
	server.microphone.Stop()
	server.desk.Down()
	<-done
	return err
}

// restore undoes the virtual screen without a running helper, in case one ever crashes.
func restore() error {
	h, err := findHypr()
	if err != nil {
		return err
	}
	if _, there := h.monitor(output); !there {
		return nil
	}
	return errors.Join(h.do("reload"), h.do("output remove "+output))
}

const unit = `[Unit]
Description=Porthole for Apple Vision Pro
PartOf=graphical-session.target
After=graphical-session.target

[Service]
ExecStart=%h/.local/bin/porthole serve
ExecStopPost=%h/.local/bin/porthole restore
Restart=on-failure
RestartSec=3

[Install]
WantedBy=graphical-session.target
`

func setup(lan bool) error {
	if _, err := exec.LookPath("sunshine"); err != nil {
		return errors.New("Porthole streams with Sunshine, which isn't installed. On Omarchy run: omarchy install service sunshine")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	if err := installSelf(filepath.Join(home, ".local/bin/porthole")); err != nil {
		return err
	}
	units := filepath.Join(home, ".config/systemd/user")
	if err := errors.Join(os.MkdirAll(units, 0o755), os.WriteFile(filepath.Join(units, "porthole.service"), []byte(unit), 0o644), writeConfig()); err != nil {
		return err
	}
	for _, command := range [][]string{{"daemon-reload"}, {"enable", "porthole"}, {"restart", "porthole"}} {
		if err := run("systemctl", append([]string{"--user"}, command...)...); err != nil {
			return err
		}
	}
	if lan {
		if err := openFirewall(); err != nil {
			return err
		}
	}
	fmt.Println("Porthole is running. On the headset, add this computer, then run here: porthole pair <PIN>")
	return nil
}

func installSelf(target string) error {
	self, err := os.Executable()
	if err != nil || self == target {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		return err
	}
	from, err := os.Open(self)
	if err != nil {
		return err
	}
	defer from.Close()
	// Writing over a running program fails, so write beside it and swap.
	to, err := os.OpenFile(target+".new", os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return err
	}
	_, err = io.Copy(to, from)
	return errors.Join(err, to.Close(), os.Rename(target+".new", target))
}

// openFirewall lets the local network in. Tailscale needs nothing, because it opens its own way through.
func openFirewall() error {
	fmt.Println("Opening Porthole's ports to the local network. This needs your password.")
	for _, network := range []string{"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"} {
		for protocol, ports := range map[string]string{"tcp": list(tcpPorts), "udp": list(udpPorts)} {
			if err := run("sudo", "ufw", "allow", "from", network, "to", "any", "port", ports, "proto", protocol, "comment", "porthole"); err != nil {
				return err
			}
		}
	}
	return nil
}

func list(ports []int) string {
	return strings.ReplaceAll(strings.Trim(fmt.Sprint(ports), "[]"), " ", ",")
}

func run(name string, arguments ...string) error {
	command := exec.Command(name, arguments...)
	command.Stdin, command.Stdout, command.Stderr = os.Stdin, os.Stdout, os.Stderr
	return command.Run()
}

func status() error {
	missing := 0
	report := func(ok bool, good, bad string) {
		if ok {
			fmt.Println("ok      ", good)
		} else {
			missing++
			fmt.Println("missing ", bad)
		}
	}
	have := func(name string) bool { _, err := exec.LookPath(name); return err == nil }
	h, err := findHypr()
	report(err == nil, "Hyprland is running", "Hyprland isn't running for this user")
	if err == nil {
		_, up := h.monitor(output)
		fmt.Printf("         Lua commands: %v, virtual screen up: %v\n", h.lua, up)
	}
	report(have("sunshine"), "Sunshine is installed", "Sunshine. On Omarchy run: omarchy install service sunshine")
	report(have("wtype"), "wtype is installed", "wtype, for typing text. Run: sudo pacman -S wtype")
	report(have("pactl"), "pactl is installed", "pactl, for the microphone. Run: sudo pacman -S libpulse")
	report(exec.Command("systemctl", "--user", "is-active", "--quiet", "porthole").Run() == nil, "The Porthole service is running", "The Porthole service. Run: porthole setup")
	paired, _ := pairedCertificates()
	fmt.Printf("         Paired devices: %d\n", len(paired))
	if missing > 0 {
		return fmt.Errorf("%d missing", missing)
	}
	return nil
}
