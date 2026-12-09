import Testing
@testable import NtfsmacGUI

@Suite struct FDAPromptCopyTests {
    @Test func namesTheExactEntryToTurnOn() {
        #expect(FDAPromptCopy.instructions.contains(FDAPromptCopy.helperServiceName))
    }

    // macOS has no API that asks for Full Disk Access; when the helper isn't listed, dragging the
    // file in is the only way, so the guide must say where it is and how to get there.
    @Test func offersAWayInWhenTheHelperIsNotListed() {
        #expect(FDAPromptCopy.instructions.contains("Show Helper in Finder"))
        #expect(FDAPromptCopy.helperPath == "/Library/PrivilegedHelperTools/com.khr898.ntfsmac.helper")
    }

    @Test func opensTheFullDiskAccessList() {
        #expect(FDAPromptCopy.settingsURL.absoluteString.hasSuffix("Privacy_AllFiles"))
    }
}
