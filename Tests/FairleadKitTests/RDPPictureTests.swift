import FairleadRDP
import Foundation
import Testing
@testable import FairleadKit

@Suite struct RDPPictureTests {
    private func update(_ picture: RDPPicture, _ width: Int, _ height: Int, complete: Bool) -> Bool {
        [UInt8](repeating: 9, count: width * height * 4).withUnsafeBufferPointer { bytes in
            var frame = fairlead_rdp_frame()
            frame.pixels = bytes.baseAddress
            (frame.width, frame.height, frame.stride) = (UInt32(width), UInt32(height), UInt32(width * 4))
            (frame.dirty_width, frame.dirty_height) = (UInt32(width), UInt32(height))
            frame.complete = complete
            return picture.update(frame)
        }
    }

    @Test func anUnfinishedPictureIsHeldBackUntilItIsComplete() {
        let picture = RDPPicture()
        var seen: [Int] = []
        #expect(update(picture, 8, 4, complete: true))
        #expect(picture.takeChanges { size, _, _, _ in seen.append(size.width) } == nil)
        #expect(update(picture, 16, 4, complete: false))
        #expect(picture.takeChanges { size, _, _, _ in seen.append(size.width) } != nil, "says when to look again")
        #expect(!update(picture, 16, 4, complete: false), "nothing new for the screen yet")
        #expect(update(picture, 16, 4, complete: true), "now there is")
        #expect(picture.takeChanges { size, _, _, _ in seen.append(size.width) } == nil)
        #expect(seen == [8, 16])
    }

    @Test func itIsNotHeldBackForEver() async throws {
        let picture = RDPPicture()
        _ = update(picture, 8, 4, complete: false)
        let wait = try #require(picture.takeChanges { _, _, _, _ in Issue.record("too early") })
        #expect(wait <= .milliseconds(500))
        try await Task.sleep(for: wait + .milliseconds(20))
        var shown = false
        picture.takeChanges { _, _, _, _ in shown = true }
        #expect(shown)
    }
}
