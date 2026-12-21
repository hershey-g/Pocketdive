// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"io"
	"os"
	"strings"
	"testing"
)

// captureStderr redirects the process stderr (log, fmt.Fprintln(os.Stderr), a panic message) into a
// buffer, on top of traceOut, so a leak through any path is caught.
func captureStderr(t *testing.T) func() string {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	saved := os.Stderr
	os.Stderr = w
	var buf strings.Builder
	done := make(chan struct{})
	go func() {
		defer close(done)
		b, _ := io.ReadAll(r)
		buf.Write(b)
	}()
	stopped := false
	stop := func() string {
		if !stopped {
			stopped = true
			os.Stderr = saved
			_ = w.Close()
			<-done
			_ = r.Close()
		}
		return buf.String()
	}
	t.Cleanup(func() { stop() })
	return stop
}

// The minted code appears on the pipe `code` line and inside the encrypted channel only. It must not
// reach the trace or stderr, for a right code or a wrong one (and neither may the wrong guess).
func TestEntryCodeNeverReachesTraceOrStderr(t *testing.T) {
	for _, tc := range []struct {
		name  string
		right bool
	}{{"right code", true}, {"wrong code", false}} {
		t.Run(tc.name, func(t *testing.T) {
			stderr := captureStderr(t)
			r := startEntryRun(t, true, 41, func(context.Context) error { return errTestDone })
			code := r.tap.shownCode(t)
			sent := code
			if !tc.right {
				sent = wrongCode(code)
			}
			r.phone.sendAfterEntry(t, codeMessage(sent))
			_ = r.wait()
			out := r.trace.String() + "\n" + stderr()
			secrets := map[string]string{
				"minted digits": code, "minted digits hyphenated": code[:3] + "-" + code[3:],
				"entered digits": sent, "entered digits hyphenated": sent[:3] + "-" + sent[3:],
			}
			assertNoSecrets(t, "trace and stderr", out, secrets)
			if !strings.Contains(out, "verify mode=entry") {
				t.Fatalf("the trace must still say verify mode=entry:\n%s", out)
			}
		})
	}
}
