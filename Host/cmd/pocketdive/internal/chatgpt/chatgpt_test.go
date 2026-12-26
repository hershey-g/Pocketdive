// SPDX-License-Identifier: GPL-3.0-only

package chatgpt

import (
	"errors"
	"strings"
	"testing"
)

type fake struct {
	running            []bool // one answer per check; the last one repeats
	ids                []string
	runErr, idErr, err error
	activated          []string
}

func (f *fake) Running(string) (bool, error) {
	if len(f.running) == 0 {
		return false, f.runErr
	}
	r := f.running[0]
	if len(f.running) > 1 {
		f.running = f.running[1:]
	}
	return r, f.runErr
}
func (f *fake) AppIDs(string) ([]string, error) { return f.ids, f.idErr }
func (f *fake) Activate(id string) error {
	f.activated = append(f.activated, id)
	return f.err
}

func TestOpen(t *testing.T) {
	id := Family + "!Main"
	broken := errors.New("synthetic")
	for name, c := range map[string]struct {
		f     fake
		want  Result
		calls int
	}{
		"closed":          {fake{ids: []string{id}}, Opened, 1},
		"running":         {fake{running: []bool{true}, ids: []string{id}}, Running, 0},
		"opened meantime": {fake{running: []bool{false, true}, ids: []string{id}}, Running, 0},
		"not installed":   {fake{}, Missing, 0},
		"running unknown": {fake{runErr: broken, ids: []string{id}}, Failed, 0},
		"lookup error":    {fake{idErr: broken}, Failed, 0},
		"ambiguous":       {fake{ids: []string{id, Family + "!Other"}}, Failed, 0},
		"wrong package":   {fake{ids: []string{"Other.App_abc!Main"}}, Failed, 0},
		"launch error":    {fake{ids: []string{id}, err: broken}, Failed, 1},
	} {
		got := Open(&c.f, func() bool { return true })
		if got != c.want || len(c.f.activated) != c.calls {
			t.Errorf("%s: result %d, activations %d", name, got, len(c.f.activated))
		}
		if strings.Contains(strings.ToLower(got.Guide()), "listening") {
			t.Errorf("%s: guidance claims listening", name)
		}
	}
}

func TestOpenCancelled(t *testing.T) {
	for _, allow := range []int{0, 1} {
		f := fake{ids: []string{Family + "!Main"}}
		checks := 0
		got := Open(&f, func() bool { checks++; return checks <= allow })
		if got != None || len(f.activated) != 0 {
			t.Fatal("opened after cancel", allow)
		}
	}
}
