import BuddiesCore
import Foundation
import Testing

@Suite("DeepLinkRoute Wave-2 Parsing")
struct NavigationRoutingWave2Tests {
    @Test("Parses pairing links across custom scheme and HTTPS")
    func pairingRoutes() throws {
        let custom = try #require(URL(string: "buddies://pair?code=abc123&server=https://mac.ts.net"))
        #expect(DeepLinkRoute.parse(custom) == .pair(urlString: custom.absoluteString))

        let tripleSlash = try #require(URL(string: "buddies:///pair?code=xyz"))
        #expect(DeepLinkRoute.parse(tripleSlash) == .pair(urlString: tripleSlash.absoluteString))

        let webPair = try #require(URL(string: "https://mac.ts.net/__auth/pair?code=secret"))
        #expect(DeepLinkRoute.parse(webPair) == .pair(urlString: webPair.absoluteString))

        let prefixedWebPair = try #require(URL(string: "https://mac.ts.net/app/__auth/pair?code=secret2"))
        #expect(DeepLinkRoute.parse(prefixedWebPair) == .pair(urlString: prefixedWebPair.absoluteString))

        let relativePair = try #require(URL(string: "/__auth/pair?code=rel123"))
        #expect(DeepLinkRoute.parse(relativePair) == .pair(urlString: relativePair.absoluteString))

        let missingCode = try #require(URL(string: "https://mac.ts.net/__auth/pair"))
        #expect(DeepLinkRoute.parse(missingCode) == nil)

        let emptyCode = try #require(URL(string: "https://mac.ts.net/__auth/pair?code="))
        #expect(DeepLinkRoute.parse(emptyCode) == nil)
    }

    @Test("Parses chat, chats, done, and channels index routes")
    func topLevelConversationAndIndexRoutes() throws {
        #expect(DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/chat/conv-1"))) == .chat(id: "conv-1"))
        #expect(DeepLinkRoute.parse(try #require(URL(string: "buddies://chat/conv-2"))) == .chat(id: "conv-2"))
        #expect(DeepLinkRoute.parse(try #require(URL(string: "/chat/conv-3"))) == .chat(id: "conv-3"))
        #expect(DeepLinkRoute.parse(try #require(URL(string: "buddies:///chat/conv-4"))) == .chat(id: "conv-4"))

        #expect(DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/chats"))) == .chats(done: false))
        #expect(DeepLinkRoute.parse(try #require(URL(string: "buddies://chats"))) == .chats(done: false))
        #expect(DeepLinkRoute.parse(try #require(URL(string: "/chats"))) == .chats(done: false))

        #expect(DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/done"))) == .chats(done: true))
        #expect(DeepLinkRoute.parse(try #require(URL(string: "buddies://done"))) == .chats(done: true))
        #expect(DeepLinkRoute.parse(try #require(URL(string: "/done"))) == .chats(done: true))

        #expect(DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/channels"))) == .channelsIndex)
        #expect(DeepLinkRoute.parse(try #require(URL(string: "buddies://channels"))) == .channelsIndex)
        #expect(DeepLinkRoute.parse(try #require(URL(string: "/channels"))) == .channelsIndex)
    }

    @Test("Parses workspace channels query combinations and precedence")
    func workspaceChannelsQueryRoutes() throws {
        let base = "https://mac.ts.net/buddies/workspaces/ws-1/channels"

        #expect(
            DeepLinkRoute.parse(try #require(URL(string: base)))
                == .workspaceChannels(workspaceId: "ws-1")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?view=home")))
                == .workspaceHome(workspaceId: "ws-1")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?view=threads")))
                == .workspaceThreads(workspaceId: "ws-1")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?view=expeditions")))
                == .workspaceExpeditions(workspaceId: "ws-1", expeditionId: nil)
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?view=expeditions&expedition=exp-9")))
                == .workspaceExpeditions(workspaceId: "ws-1", expeditionId: "exp-9")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?channel=ch-1")))
                == .channel(workspaceId: "ws-1", channelId: "ch-1")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?channel=ch-1&thread=root-1")))
                == .thread(workspaceId: "ws-1", channelId: "ch-1", rootId: "root-1", linkedPostId: nil)
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?channel=ch-1&thread=root-1&post=reply-7")))
                == .thread(workspaceId: "ws-1", channelId: "ch-1", rootId: "root-1", linkedPostId: "reply-7")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?task=task-42")))
                == .task(workspaceId: "ws-1", channelId: nil, taskId: "task-42")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?channel=ch-1&task=task-42")))
                == .task(workspaceId: "ws-1", channelId: "ch-1", taskId: "task-42")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?dm=conv-dm-1")))
                == .dm(workspaceId: "ws-1", conversationId: "conv-dm-1")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "\(base)?workers=buddy-9")))
                == .workers(workspaceId: "ws-1", buddyId: "buddy-9")
        )

        // Precedence matches channels-view.ts: workers > dm > view > thread > task > channel.
        #expect(
            DeepLinkRoute.parse(
                try #require(URL(string: "\(base)?channel=ch-1&thread=r-1&post=p-1&dm=conv-dm&workers=b-1"))
            ) == .workers(workspaceId: "ws-1", buddyId: "b-1")
        )
        #expect(
            DeepLinkRoute.parse(
                try #require(URL(string: "\(base)?channel=ch-1&thread=r-1&post=p-1&dm=conv-dm"))
            ) == .dm(workspaceId: "ws-1", conversationId: "conv-dm")
        )
    }

    @Test("Parses custom-scheme channel and thread links")
    func customSchemeChannelRoutes() throws {
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddies://channels/ws-1")))
                == .workspaceChannels(workspaceId: "ws-1")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddies://channels/ws-1/ch-2")))
                == .channel(workspaceId: "ws-1", channelId: "ch-2")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddies://channels/ws-1/ch-2?thread=root-3")))
                == .thread(workspaceId: "ws-1", channelId: "ch-2", rootId: "root-3", linkedPostId: nil)
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddies://channels/ws-1/ch-2?thread=root-3&post=reply-4")))
                == .thread(workspaceId: "ws-1", channelId: "ch-2", rootId: "root-3", linkedPostId: "reply-4")
        )
    }

    @Test("Parses buddy directory, buddy detail/tab, workspace activity, and expeditions")
    func buddyWorkspaceAndExpeditionRoutes() throws {
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/buddies")))
                == .buddyDirectory
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddies://buddies")))
                == .buddyDirectory
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/buddies/buddy-1")))
                == .buddy(id: "buddy-1", tab: nil)
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/buddies/buddy-1/schedules")))
                == .buddy(id: "buddy-1", tab: "schedules")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddies://buddies/buddy-1/memory")))
                == .buddy(id: "buddy-1", tab: "memory")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/buddies/workspaces/ws-42")))
                == .workspaceActivity(workspaceId: "ws-42")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddies://buddies/workspaces/ws-42")))
                == .workspaceActivity(workspaceId: "ws-42")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/buddies/workspaces/ws-42/channels?channel=ch-9")))
                == .channel(workspaceId: "ws-42", channelId: "ch-9")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/expeditions")))
                == .expeditions
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "https://mac.ts.net/expeditions/exp-1")))
                == .expedition(id: "exp-1")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddies://expeditions/exp-2")))
                == .expedition(id: "exp-2")
        )
    }

    @Test("Parses buddy:, task:, and expedition: custom schemes")
    func directCustomSchemes() throws {
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddy:Buddy_ABC")))
                == .buddy(id: "Buddy_ABC", tab: nil)
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddy:buddy-1/working-memory")))
                == .buddy(id: "buddy-1", tab: "working-memory")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "buddy://buddy-2")))
                == .buddy(id: "buddy-2", tab: nil)
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "task:task_01a1")))
                == .task(workspaceId: nil, channelId: nil, taskId: "task_01a1")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "task://task_02b2")))
                == .task(workspaceId: nil, channelId: nil, taskId: "task_02b2")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "expedition:exp_99")))
                == .expedition(id: "exp_99")
        )
        #expect(
            DeepLinkRoute.parse(try #require(URL(string: "expedition://exp_100")))
                == .expedition(id: "exp_100")
        )
    }

    @Test("Decodes percent-encoded IDs and ignores invalid or unrelated URLs")
    func encodingAndInvalidRoutes() throws {
        let encoded = try #require(
            URL(string: "https://mac.ts.net/buddies/workspaces/ws%201/channels?channel=ch%2F2&thread=t%203&post=p%204")
        )
        #expect(
            DeepLinkRoute.parse(encoded)
                == .thread(workspaceId: "ws 1", channelId: "ch/2", rootId: "t 3", linkedPostId: "p 4")
        )

        let invalid = [
            "https://example.com/about",
            "buddies://unknown/resource",
            "buddies://chat/",
            "https://mac.ts.net/buddies/workspaces",
            "https://mac.ts.net/buddies/workspaces/",
            "buddy:",
            "task:",
            "expedition:",
            "mailto:test@example.com",
            "javascript:alert(1)",
        ]
        for raw in invalid {
            let url = try #require(URL(string: raw))
            #expect(DeepLinkRoute.parse(url) == nil, "Expected nil for \(raw)")
        }
    }
}
