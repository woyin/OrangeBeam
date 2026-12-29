import AppKit
@testable import OrangeBeamAppKit
import Foundation
import OrangeBeamCore

func runReopenHandlingTests() {
    runTest("reopen shows controls only for a hidden panel outside demo and exit") {
        let selector = Selector(("applicationShouldHandleReopen:hasVisibleWindows:"))
        guard class_getInstanceMethod(AppController.self, selector) != nil else {
            throw MessageError("AppController is missing applicationShouldHandleReopen")
        }
        var shows = 0
        func reopen(
            isDemo: Bool = false,
            isExiting: Bool = false,
            hasFinishedLaunching: Bool = true,
            panelVisible: Bool = false
        ) -> Bool {
            AppController.handleReopen(
                isDemo: isDemo,
                isExiting: isExiting,
                hasFinishedLaunching: hasFinishedLaunching,
                panelVisible: panelVisible,
                showControls: { shows += 1 }
            )
        }
        shows = 0
        check(!reopen(), "handled reopen must return false")
        check(shows == 1, "hidden panel must reuse showControls once")
        shows = 0
        check(!reopen(panelVisible: true), "visible panel reopen must return false")
        check(shows == 0, "visible panel must not show or refocus again")
        shows = 0
        check(!reopen(hasFinishedLaunching: false), "unfinished launch reopen must return false")
        check(shows == 0, "first launch must not duplicate showControls")
        shows = 0
        check(!reopen(isDemo: true), "demo reopen must return false")
        check(shows == 0, "demo must never open the control panel")
        shows = 0
        check(!reopen(isExiting: true), "exiting reopen must return false")
        check(shows == 0, "termination must not open the control panel")
        shows = 0
        check(!reopen(isDemo: true, isExiting: true, hasFinishedLaunching: false, panelVisible: true))
        check(shows == 0, "disabled reopen combinations must stay inert")
        print("PASS reopen: hidden panel shows once, existing visible panel, startup, demo and exit are inert")
    }
}
