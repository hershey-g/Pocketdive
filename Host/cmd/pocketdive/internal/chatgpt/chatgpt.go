// SPDX-License-Identifier: GPL-3.0-only

// Package chatgpt decides whether to open the official ChatGPT app. It never
// types, clicks or reads anything in it.
package chatgpt

import "strings"

// Family is the Microsoft Store package of the official ChatGPT app (winget
// OpenAI.ChatGPT). ChatGPT Classic (OpenAI.ChatGPT-Desktop) is a different app.
const Family = "OpenAI.Codex_2p2nqsd0c76g0"

// AppExecutable reports whether a process name may be the app. The caller must
// still verify that the process belongs to Family.
func AppExecutable(name string) bool {
	return strings.EqualFold(name, "ChatGPT.exe") || strings.EqualFold(name, "Codex.exe")
}

// MainPackage picks the only main package among the full names installed for a
// family. A full name is Name_Version_Architecture_ResourceId_PublisherId, and
// the main app has no resource ID. Unexpected names or several mains fail.
func MainPackage(family string, names []string) (int, bool) {
	found := -1
	for i, name := range names {
		p := strings.Split(name, "_")
		if len(p) != 5 || !strings.EqualFold(p[0]+"_"+p[4], family) {
			return -1, false
		}
		if p[3] != "" {
			continue
		}
		if found >= 0 {
			return -1, false
		}
		found = i
	}
	return found, found >= 0
}

type Result int

const (
	None Result = iota // nothing asked, or cancelled
	Running
	Opened
	Missing
	Failed
)

// Guide is local text for the panel. It never claims anything is listening.
func (r Result) Guide() string {
	switch r {
	case Running:
		return "ChatGPT is open. If needed, select Skydive there and use CABLE Output as its mic."
	case Opened:
		return "Asked Windows to open ChatGPT. If needed, select Skydive there and use CABLE Output as its mic."
	case Missing:
		return "ChatGPT app not found. Install it from the Microsoft Store, then select Skydive with CABLE Output as its mic."
	case Failed:
		return "Could not open ChatGPT. Open it yourself, then select Skydive with CABLE Output as its mic."
	}
	return ""
}

// System is the part of Windows that Open needs.
type System interface {
	// Running reports whether the package's app is open in this login session.
	Running(family string) (bool, error)
	// AppIDs lists the installed package's application IDs. Empty means not installed.
	AppIDs(family string) ([]string, error)
	Activate(id string) error
}

// Open starts the app only when it is certainly closed. wanted turns false when
// sharing stops or the viewer leaves.
func Open(s System, wanted func() bool) Result {
	if !wanted() {
		return None
	}
	if running, err := s.Running(Family); err != nil {
		return Failed
	} else if running {
		return Running
	}
	ids, err := s.AppIDs(Family)
	if err != nil {
		return Failed
	}
	if len(ids) == 0 {
		return Missing
	}
	// Do not guess between several entry points.
	if len(ids) != 1 || !strings.HasPrefix(ids[0], Family+"!") {
		return Failed
	}
	// The person may have opened it during the lookup.
	if running, err := s.Running(Family); err != nil {
		return Failed
	} else if running {
		return Running
	}
	if !wanted() {
		return None
	}
	if s.Activate(ids[0]) != nil {
		return Failed
	}
	return Opened
}
