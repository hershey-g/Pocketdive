// SPDX-License-Identifier: GPL-3.0-only
import Foundation

// Compile alongside the PrivateDisplay and PrivateDisplayRequests declarations from Link.swift.
@main struct PrivateViewerTests {
  static func main() {
    var requests = PrivateDisplayRequests()
    precondition(!requests.request(.second))
    precondition(!requests.accept("PH1:virtual:on"))
    precondition(requests.accept("PH1:ready"))
    precondition(requests.request(.second))
    precondition(!requests.request(.virtual))
    precondition(requests.accept("PH1:virtual:off"))
    precondition(requests.pending == .second)
    precondition(!requests.accept("PH1:second:garbage"))
    precondition(requests.pending == .second)
    precondition(requests.accept("PH1:second:on"))
    precondition(requests.pending == nil)
    precondition(requests.notice == "Second display approved")
    precondition(requests.request(.virtual))
    precondition(requests.accept("PH1:virtual:off"))
    precondition(requests.pending == nil)
    precondition(requests.notice == "Virtual display unavailable or declined")
    requests = PrivateDisplayRequests()
    precondition(!requests.request(.virtual))
    precondition(PrivateDisplay.both.request == "pair")
    precondition(PrivateDisplay.second.request == "second")
    print("Private viewer protocol checks passed")
  }
}
