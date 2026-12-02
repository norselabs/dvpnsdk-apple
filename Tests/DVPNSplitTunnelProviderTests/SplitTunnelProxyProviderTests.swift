//
//  SplitTunnelProxyProviderTests.swift
//  DVPNSplitTunnelProviderTests
//

#if os(macOS)
import DVPNSplitTunnelCore
@testable import DVPNSplitTunnelProvider
import Foundation
import Testing

/// The provider's answers to the app's messages. `SplitTunnelManager` takes only the message itself as "the setting
/// was read", and restarts a proxy that answers anything else. The answer is tested without a provider: one made
/// outside an extension does not run.
struct SplitTunnelProxyProviderTests {
    @Test
    func aSettingChangeIsReadAndAnsweredWithTheMessage() {
        let message = SplitTunnelMessage.reloadSettings.data
        var reloads = 0

        let answer = SplitTunnelProxyProvider.answer(to: message) { reloads += 1 }

        #expect(answer == message)
        #expect(reloads == 1)
    }

    /// No bytes, a message the provider does not know, or more than a message.
    @Test(arguments: [Data(), Data([0]), Data([1, 1])])
    func anythingElseIsAnsweredWithNothing(message: Data) {
        var reloads = 0

        let answer = SplitTunnelProxyProvider.answer(to: message) { reloads += 1 }

        #expect(answer == nil)
        #expect(reloads == 0)
    }
}
#endif
