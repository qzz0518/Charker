package app

import (
	"errors"
	"testing"

	"charker/internal/a2687"
	"charker/internal/session"
)

// #7: only a refused select means the picture has left the charger.
func TestShownCoverResult(t *testing.T) {
	ref := a2687.NewCoverImageReference(0x0001_B105, 0xDEADBEEF)
	cases := []struct {
		name     string
		reported uint16
		known    bool
		err      error
		phase    string
		remedy   string
		evicted  bool
	}{
		{"switched", ref.ReportedID(), true, nil, "reselected", "", false},
		{"refused", 0, false, &session.CoverTransferError{Kind: session.CoverSelectRejected, Status: 0x11}, "failed", "noLongerInCharger", true},
		{"unanswered", 0, false, &session.CoverTransferError{Kind: session.CoverSelectUnanswered}, "failed", "nothingWritten", false},
		{"other error", 0, false, errors.New("link down"), "failed", "nothingWritten", false},
		{"accepted, read back another", 0x1234, true, nil, "failed", "selectionDidNotTake", false},
		{"accepted, not read back", 0, false, nil, "failed", "selectionDidNotTake", false},
	}
	for _, c := range cases {
		phase, failure, evicted := shownCoverResult(ref, c.reported, c.known, c.err)
		remedy := ""
		if failure != nil {
			remedy = failure.Remedy
		}
		if phase != c.phase || remedy != c.remedy || evicted != c.evicted {
			t.Errorf("%s: got %q %q evicted=%v, want %q %q evicted=%v", c.name, phase, remedy, evicted, c.phase, c.remedy, c.evicted)
		}
	}
}

// #7: a push is remembered per charger, offered only while the cover is
// still the one that was pushed, and survives a restart.
func TestPushedCoversArePerChargerAndFollowTheCrop(t *testing.T) {
	base := t.TempDir()
	dm := &devicesModel{
		pushed: map[int]map[string]a2687.CoverImageReference{},
		library: []ArtworkView{
			{ID: 0, coverHash: 0xAAAA},
			{ID: 1, coverHash: 0xBBBB},
		},
	}
	dm.rememberPushedLocked(base, 0, "home", a2687.NewCoverImageReference(0x10001, 0xAAAA))
	dm.rememberPushedLocked(base, 1, "home", a2687.NewCoverImageReference(0x10002, 0x0BAD)) // re-cropped since
	dm.rememberPushedLocked(base, 1, "office", a2687.NewCoverImageReference(0x10002, 0xBBBB))
	dm.rememberPushedLocked(base, 0, "", a2687.NewCoverImageReference(0x10003, 0xAAAA)) // demo / unknown

	if got := dm.pushedSlotsLocked("home"); len(got) != 1 || got[0] != 0 {
		t.Errorf("home slots = %v, want [0]", got)
	}
	if got := dm.pushedSlotsLocked("office"); len(got) != 1 || got[0] != 1 {
		t.Errorf("office slots = %v, want [1]", got)
	}
	if got := dm.pushedSlotsLocked(""); len(got) != 0 {
		t.Errorf("no charger slots = %v, want none", got)
	}

	loaded := loadPushed(base)
	if len(loaded) != 2 || loaded[0]["home"].PictureID != 0x10001 || loaded[1]["office"].Hash != 0xBBBB {
		t.Fatalf("round trip = %+v", loaded)
	}

	dm.forgetPushedLocked(base, 1, "office")
	if _, ok := loadPushed(base)[1]["office"]; ok {
		t.Error("office record survived being forgotten")
	}
	if _, ok := loadPushed(base)[1]["home"]; !ok {
		t.Error("forgetting one charger dropped the other")
	}
	dm.forgetPushedLocked(base, 1, "")
	if _, ok := loadPushed(base)[1]; ok {
		t.Error("deleting the screen kept its records")
	}
}
