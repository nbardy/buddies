import BuddiesUI
import Foundation
import Testing

@Suite("DeepLinkRouter")
struct DeepLinkRouterTests {
    @Test("Parses custom-scheme and HTTPS pairing URLs")
    func pairingLinks() throws {
        let customScheme = try #require(URL(string: "buddies://pair?code=abc123&server=https://mac.ts.net"))
        #expect(DeepLinkRouter.parse(customScheme) == .pair(urlString: customScheme.absoluteString))

        let webPair = try #require(URL(string: "https://mac.ts.net/__auth/pair?code=xyz"))
        #expect(DeepLinkRouter.parse(webPair) == .pair(urlString: webPair.absoluteString))

        let missingCode = try #require(URL(string: "https://mac.ts.net/__auth/pair"))
        #expect(DeepLinkRouter.parse(missingCode) == nil)
    }

    @Test("Parses custom-scheme and HTTPS chat links")
    func chatLinks() throws {
        let customChat = try #require(URL(string: "buddies://chat/conv-123"))
        #expect(DeepLinkRouter.parse(customChat) == .conversation(id: "conv-123"))

        let webChat = try #require(URL(string: "https://mac.ts.net/chat/conv-123"))
        #expect(DeepLinkRouter.parse(webChat) == .conversation(id: "conv-123"))
    }

    @Test("Parses custom-scheme and HTTPS channel and thread links")
    func channelAndThreadLinks() throws {
        let customChannel = try #require(URL(string: "buddies://channels/ws1/ch2"))
        #expect(
            DeepLinkRouter.parse(customChannel)
                == .channel(workspaceId: "ws1", channelId: "ch2", threadId: nil)
        )

        let customThread = try #require(URL(string: "buddies://channels/ws1/ch2?thread=post9"))
        #expect(
            DeepLinkRouter.parse(customThread)
                == .channel(workspaceId: "ws1", channelId: "ch2", threadId: "post9")
        )

        let webThread = try #require(
            URL(string: "https://mac.ts.net/buddies/workspaces/ws1/channels?channel=ch2&thread=post9")
        )
        #expect(
            DeepLinkRouter.parse(webThread)
                == .channel(workspaceId: "ws1", channelId: "ch2", threadId: "post9")
        )

        let webChannelOnly = try #require(
            URL(string: "https://mac.ts.net/buddies/workspaces/ws1/channels?channel=ch2")
        )
        #expect(
            DeepLinkRouter.parse(webChannelOnly)
                == .channel(workspaceId: "ws1", channelId: "ch2", threadId: nil)
        )
    }

    @Test("Returns nil for invalid or unrelated URLs")
    func invalidAndUnrelatedLinks() throws {
        let urls = [
            "https://example.com/about",
            "buddies://unknown/resource",
            "buddies://chat/",
            "buddies://channels/only-ws",
            "https://mac.ts.net/buddies/workspaces/ws1/channels",
            "https://mac.ts.net/__auth/pair?code=",
        ]
        for raw in urls {
            let url = try #require(URL(string: raw))
            #expect(DeepLinkRouter.parse(url) == nil)
        }
    }
}
