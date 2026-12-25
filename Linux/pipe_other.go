//go:build !linux

package main

import "os"

// Only so the tests run on a Mac.
func shortenPipe(*os.File) {}
