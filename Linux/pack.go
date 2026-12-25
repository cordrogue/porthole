package main

import "sort"

type Rect struct{ X, Y, W, H int }

// Space left between popped-out windows, so scaling one never picks up its neighbor's edge.
const gap = 8

func (a Rect) overlaps(b Rect) bool {
	return a.X < b.X+b.W+gap && b.X < a.X+a.W+gap && a.Y < b.Y+b.H+gap && b.Y < a.Y+a.H+gap
}

// place finds the highest, then leftmost, free spot of the given size beside the rectangles already in use.
func place(w, h int, used []Rect, width, height int) (Rect, bool) {
	xs, ys := []int{0}, []int{0}
	for _, r := range used {
		xs = append(xs, r.X+r.W+gap)
		ys = append(ys, r.Y+r.H+gap)
	}
	sort.Ints(xs)
	sort.Ints(ys)
	for _, y := range ys {
		for _, x := range xs {
			spot := Rect{x, y, w, h}
			if x+w > width || y+h > height {
				continue
			}
			free := true
			for _, r := range used {
				if spot.overlaps(r) {
					free = false
					break
				}
			}
			if free {
				return spot, true
			}
		}
	}
	return Rect{}, false
}

// arrange fits window id at w by h among the others. It leaves the others where they are if it can,
// moves them if it must, and shrinks the new window as a last resort.
func arrange(id string, w, h int, current map[string]Rect, width, height int) (map[string]Rect, bool) {
	const smallestW, smallestH = 480, 320
	w, h = min(w, width), min(h, height)
	others := make([]string, 0, len(current))
	for other := range current {
		if other != id {
			others = append(others, other)
		}
	}
	// Tall windows first packs tightest. The name breaks ties so the result never depends on map order.
	sort.Slice(others, func(i, j int) bool {
		a, b := current[others[i]], current[others[j]]
		if a.H != b.H {
			return a.H > b.H
		}
		return others[i] < others[j]
	})
	for w >= smallestW && h >= smallestH {
		used, out := []Rect{}, map[string]Rect{}
		for _, other := range others {
			used = append(used, current[other])
			out[other] = current[other]
		}
		if spot, ok := place(w, h, used, width, height); ok {
			out[id] = spot
			return out, true
		}
		if out, ok := repack(id, w, h, others, current, width, height); ok {
			return out, true
		}
		w, h = w*85/100, h*85/100
	}
	return nil, false
}

func repack(id string, w, h int, others []string, current map[string]Rect, width, height int) (map[string]Rect, bool) {
	out, used, placed := map[string]Rect{}, []Rect{}, false
	add := func(name string, w, h int) bool {
		spot, ok := place(w, h, used, width, height)
		if ok {
			out[name] = spot
			used = append(used, spot)
		}
		return ok
	}
	for _, other := range others {
		if !placed && h >= current[other].H {
			if placed = true; !add(id, w, h) {
				return nil, false
			}
		}
		if !add(other, current[other].W, current[other].H) {
			return nil, false
		}
	}
	return out, placed || add(id, w, h)
}
