package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
)

// The bytes shared with Kit/Sources/PortholeKit/Helper.swift. Each message is a four-byte length,
// a kind byte, then the body. The length counts the kind byte. testdata holds examples both sides test against.
const (
	kindJSON  = 0
	kindSound = 1
	wireLimit = 1 << 20
)

type Region struct {
	X      float64 `json:"x"`
	Y      float64 `json:"y"`
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
}

type ScreenRequest struct {
	Width    int     `json:"width"`
	Height   int     `json:"height"`
	Room     int     `json:"room"` // Extra rows under the desktop, for popped-out windows.
	FPS      int     `json:"fps"`
	Scale    float64 `json:"scale"`
	TakeOver bool    `json:"takeOver"`
}

type Command struct {
	Op     string         `json:"op"`
	Text   string         `json:"text,omitempty"`
	Window string         `json:"window,omitempty"`
	Width  int            `json:"width,omitempty"`
	Height int            `json:"height,omitempty"`
	On     bool           `json:"on,omitempty"`
	Screen *ScreenRequest `json:"screen,omitempty"`
}

type SceneWindow struct {
	ID      string `json:"id"`
	Title   string `json:"title"`
	App     string `json:"app"`
	Region  Region `json:"region"` // Empty when the window isn't on screen.
	Out     bool   `json:"out"`
	Focused bool   `json:"focused"`
}

type Scene struct {
	Desktop Region        `json:"desktop"`
	Width   int           `json:"width"`
	Height  int           `json:"height"`
	Windows []SceneWindow `json:"windows"`
}

type Event struct {
	Op     string `json:"op"`
	Width  int    `json:"width,omitempty"`
	Height int    `json:"height,omitempty"`
	Scene  *Scene `json:"scene,omitempty"`
	Text   string `json:"text,omitempty"`
}

func writeEvent(w io.Writer, event Event) error {
	body, err := json.Marshal(event)
	if err != nil {
		return err
	}
	head := binary.BigEndian.AppendUint32(nil, uint32(len(body)+1))
	_, err = w.Write(append(append(head, kindJSON), body...))
	return err
}

func readMessage(r io.Reader) (kind byte, body []byte, err error) {
	var head [5]byte
	if _, err = io.ReadFull(r, head[:]); err != nil {
		return
	}
	length := binary.BigEndian.Uint32(head[:4])
	if length < 1 || length > wireLimit {
		return 0, nil, fmt.Errorf("message length %d", length)
	}
	body = make([]byte, length-1)
	_, err = io.ReadFull(r, body)
	return head[4], body, err
}
