import Foundation

let renderDirectory = FileManager.default.temporaryDirectory
    .appendingPathComponent("orangebeam-app-qa-\(UUID().uuidString)")
runTest("render fixtures, tabs, countdown and coordinator QA") {
    try runRenderQATests(directory: renderDirectory)
}
try? FileManager.default.removeItem(at: renderDirectory)
runResourceLoadingTests()
runArchitectureTests()
runReopenHandlingTests()
runUpdateScheduleTests()
runUpdateSelfUpdateTests()
runAppSelfUpdaterTests()
runKeyboardInjectorTests()
runMouseScrollControllerTests()
MainActor.assumeIsolated { runShottrScrollGuardTests() }
MainActor.assumeIsolated { runScrollExceptionsEditorTests() }
runVirtualAudioOutputTests()
runAudioDriverInstallerTests()
runXiaomiIntegrationTests()
runXiaomiBluetoothBridgeTests()
runVoiceSessionTests()
runFrameScheduleTests()
runMagnifierPerformanceTests()
runOverlayLifecycleTests()

print("OrangeBeamAppTests: \(passedTests) passed, \(failedTests) failed (\(passedAssertions) assertions)")
exit(failedTests == 0 ? 0 : 1)
