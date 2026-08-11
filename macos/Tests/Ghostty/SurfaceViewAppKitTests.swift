import Foundation
@testable import Ghostty
import Testing

struct SurfaceViewAppKitTests {
    @Test(arguments: ["default", "always"])
    func persistedScrollbackUsesRestorableSurfaceIdentity(
        windowSaveState: String
    ) {
        let id = UUID()

        #expect(
            Ghostty.SurfaceView.persistedScrollbackSessionUUID(
                id: id,
                windowSaveState: windowSaveState,
                command: nil
            ) == id
        )
    }

    @Test func persistedScrollbackRejectsNonrestorableSurfaceIdentity() {
        let id = UUID()

        #expect(
            Ghostty.SurfaceView.persistedScrollbackSessionUUID(
                id: id,
                windowSaveState: "never",
                command: nil
            ) == nil
        )
        #expect(
            Ghostty.SurfaceView.persistedScrollbackSessionUUID(
                id: id,
                windowSaveState: "always",
                command: "/usr/bin/printf custom"
            ) == nil
        )
    }

    @Test(arguments: [
        ("\u{0008}", true),
        ("\u{001F}", true),
        ("\u{007F}", false),
        (" ", false),
        ("h", false),
        ("", false),
        ("\u{0009}x", false),
        ("\u{0009}\u{0009}", false),
    ])
    func suppressesOnlySingleC0ControlTextWhileComposing(
        text: String,
        expected: Bool
    ) {
        #expect(
            Ghostty.SurfaceView.shouldSuppressComposingControlInput(
                text,
                composing: true
            ) == expected
        )
    }

    @Test func doesNotSuppressControlTextWhenNotComposing() {
        #expect(
            Ghostty.SurfaceView.shouldSuppressComposingControlInput(
                "\u{0008}",
                composing: false
            ) == false
        )
    }

    @Test func doesNotSuppressMissingText() {
        #expect(
            Ghostty.SurfaceView.shouldSuppressComposingControlInput(
                nil,
                composing: true
            ) == false
        )
    }
}
