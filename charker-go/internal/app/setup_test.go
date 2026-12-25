package app

import (
	"testing"

	"github.com/egoist/mygo"
)

// The real 160W waits for its account id; the 250W, the simulator and an
// unfinished setup do not ask for it here.
func TestNeedsA2687Account(t *testing.T) {
	a := New(Config{DataDir: t.TempDir()})
	const owner = "0123456789abcdef0123456789abcdef01234567"
	cases := []struct {
		setup, demo bool
		mode, owner string
		want        bool
	}{
		{true, false, "bluetooth", "", true},
		{true, false, "bluetooth", owner, false},
		{true, false, "cloud", "", false},
		{true, true, "bluetooth", "", false},
		{false, false, "bluetooth", "", false},
	}
	for _, c := range cases {
		a.mu.Lock()
		a.prefs.InitialSetupCompleted = c.setup
		a.prefs.DemoMode, a.demo = c.demo, c.demo
		a.prefs.ConnectionMode = c.mode
		a.prefs.OwnerUserID = c.owner
		got := a.needsA2687AccountLocked()
		a.mu.Unlock()
		if got != c.want {
			t.Errorf("setup=%v demo=%v mode=%q owner=%v: got %v, want %v", c.setup, c.demo, c.mode, c.owner != "", got, c.want)
		}
	}
}

// Only a start at login stays in the tray, and only when there is an icon to
// open the window from and nothing left to set up in it.
func TestStartsInTray(t *testing.T) {
	const owner = "0123456789abcdef0123456789abcdef01234567"
	cases := []struct {
		name                 string
		atLogin, tray, setup bool
		owner                string
		want                 bool
	}{
		{"at login", true, true, true, owner, true},
		{"opened by the user", false, true, true, owner, false},
		{"no tray icon", true, false, true, owner, false},
		{"setup not finished", true, true, false, owner, false},
		{"160W without its account", true, true, true, "", false},
	}
	for _, c := range cases {
		a := New(Config{DataDir: t.TempDir()})
		a.prefs.InitialSetupCompleted = c.setup
		a.prefs.OwnerUserID = c.owner
		if c.tray {
			a.tray = &mygo.Tray{}
		}
		if got := a.startsInTray(c.atLogin); got != c.want {
			t.Errorf("%s: got %v, want %v", c.name, got, c.want)
		}
	}
}
