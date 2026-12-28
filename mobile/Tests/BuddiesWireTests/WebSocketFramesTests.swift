import BuddiesWire
import Foundation
import Testing

@Suite("WebSocket Frames, ClientMessage & Close Classification")
struct WebSocketFramesTests {
    private var decoder: JSONDecoder { BuddiesDateCoding.makeDecoder() }
    private var encoder: JSONEncoder { BuddiesDateCoding.makeEncoder() }

    private func decodeFrame(_ json: String) throws -> ServerFrame {
        try decoder.decode(ServerFrame.self, from: Data(json.utf8))
    }

    private func encodeJSONObject(_ message: ClientMessage) throws -> [String: Any] {
        let data = try encoder.encode(message)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try #require(obj)
    }

    // MARK: - ServerFrame decoding

    @Test("ServerFrame decodes hello, rows, removed, and ready frames")
    func decodeLifecycleFrames() throws {
        let helloJSON = """
        {
          "type": "hello",
          "protocol": { "version": 4 },
          "defaultCwd": "/Users/dev/buddies",
          "loading": true,
          "archivedBuddyIds": ["b_old"],
          "totalRows": 42,
          "hasMore": true,
          "nextCursor": { "activityAt": 1000, "id": "conv_1" },
          "cwds": ["/Users/dev/buddies"],
          "buddies": [],
          "rows": [
            {
              "id": "conv_1",
              "kind": { "t": "chat" },
              "provider": "claude",
              "cwd": 0,
              "label": "Hello",
              "createdAt": 900,
              "activityAt": 1000,
              "messageCount": 2
            }
          ]
        }
        """
        let helloFrame = try decodeFrame(helloJSON)
        guard case let .hello(payload) = helloFrame else {
            Issue.record("Expected .hello, got \(helloFrame)")
            return
        }
        #expect(payload.protocolVersion == 4)
        #expect(payload.defaultCwd == "/Users/dev/buddies")
        #expect(payload.loading == true)
        #expect(payload.archivedBuddyIds == ["b_old"])
        #expect(payload.totalRows == 42)
        #expect(payload.hasMore == true)
        #expect(payload.nextCursor == RowCursor(activityAt: 1000, id: "conv_1"))
        #expect(try payload.encoded.decodeRows().count == 1)

        let rowsFrame = try decodeFrame(#"{"type":"rows","cwds":[],"buddies":[],"rows":[]}"#)
        #expect(rowsFrame == .rows(EncodedRows()))

        let removedFrame = try decodeFrame(#"{"type":"removed","ids":["c1","c2"]}"#)
        #expect(removedFrame == .removed(ids: ["c1", "c2"]))

        let readyFrame = try decodeFrame(#"{"type":"ready","conversationIds":["c3"],"totalRows":1,"hasMore":false}"#)
        #expect(readyFrame == .ready(ReadyPayload(conversationIds: ["c3"], totalRows: 1, hasMore: false, nextCursor: nil)))
    }

    @Test("ServerFrame decodes patch and ack (created, accepted, rejected) frames")
    func decodePatchAndAckFrames() throws {
        let patchFrame = try decodeFrame(#"{"type":"patch","id":"c1","patch":{"t":"run","run":"streaming"}}"#)
        #expect(patchFrame == .patch(id: "c1", patch: .run(.streaming)))

        let createdAck = try decodeFrame(#"{"type":"ack","commandId":"cmd_1","result":{"t":"created","rows":{"cwds":[],"buddies":[],"rows":[]}}}"#)
        #expect(createdAck == .ack(commandId: "cmd_1", result: .created(rows: EncodedRows())))

        let acceptedAck = try decodeFrame(#"{"type":"ack","commandId":"cmd_2","result":{"t":"accepted"}}"#)
        #expect(acceptedAck == .ack(commandId: "cmd_2", result: .accepted))

        let rejectedAck = try decodeFrame("""
        {
          "type": "ack",
          "commandId": "cmd_3",
          "result": {
            "t": "rejected",
            "conversationId": "c1",
            "error": { "code": "revision_mismatch", "message": "Stale revision" }
          }
        }
        """)
        #expect(
            rejectedAck == .ack(
                commandId: "cmd_3",
                result: .rejected(
                    conversationId: "c1",
                    error: CommandError(code: "revision_mismatch", message: "Stale revision")
                )
            )
        )
    }

    @Test("ServerFrame decodes message, chunk, message_complete, and error frames")
    func decodeStreamingAndErrorFrames() throws {
        let msgParts = try decodeFrame(#"{"type":"message","conversationId":"c1","role":"assistant","body":{"t":"parts","parts":[{"t":"text","text":"Hi"}]}}"#)
        #expect(msgParts == .message(conversationId: "c1", role: .assistant, body: .parts([.text("Hi")])))

        let msgLegacy = try decodeFrame(#"{"type":"message","conversationId":"c1","role":"user","content":"Legacy"}"#)
        #expect(msgLegacy == .message(conversationId: "c1", role: .user, body: .text("Legacy")))

        #expect(throws: DecodingError.self) {
            _ = try decodeFrame(#"{"type":"message","conversationId":"c1","role":"user"}"#)
        }

        let chunk = try decodeFrame(#"{"type":"chunk","conversationId":"c1","text":"abc"}"#)
        #expect(chunk == .chunk(conversationId: "c1", text: "abc"))

        let completeWithReason = try decodeFrame(#"{"type":"message_complete","conversationId":"c1","reason":"out_of_tokens"}"#)
        #expect(completeWithReason == .messageComplete(conversationId: "c1", reason: .outOfTokens))

        let completeNoReason = try decodeFrame(#"{"type":"message_complete","conversationId":"c1"}"#)
        #expect(completeNoReason == .messageComplete(conversationId: "c1", reason: nil))

        let err = try decodeFrame(#"{"type":"error","message":"boom"}"#)
        #expect(err == .error(message: "boom"))
    }

    @Test("ServerFrame decodes buddy invalidation frames including ChannelThreads variants")
    func decodeBuddyInvalidationFrames() throws {
        let archived = try decodeFrame(#"{"type":"buddy_archived","buddyId":"b_1"}"#)
        #expect(archived == .buddy(.buddyArchived(buddyId: "b_1")))

        let changed = try decodeFrame(#"{"type":"buddies_changed"}"#)
        #expect(changed == .buddy(.buddiesChanged))

        let channelAll = try decodeFrame(#"{"type":"channel_changed","channelId":"ch_1","threads":"all"}"#)
        #expect(channelAll == .buddy(.channelChanged(channelId: "ch_1", threads: .all)))

        let channelIds = try decodeFrame(#"{"type":"channel_changed","channelId":"ch_1","threads":["p_1","p_2"]}"#)
        #expect(channelIds == .buddy(.channelChanged(channelId: "ch_1", threads: .ids(["p_1", "p_2"]))))

        let channelOmitted = try decodeFrame(#"{"type":"channel_changed","channelId":"ch_1"}"#)
        #expect(channelOmitted == .buddy(.channelChanged(channelId: "ch_1", threads: .all)))
    }

    @Test("ServerFrame detects v2 init skew, non-v4 hello skew, and degrades unknown frame types")
    func decodeSkewAndUnknownFrames() throws {
        let v2Init = try decodeFrame(#"{"type":"init","protocol":{"version":2}}"#)
        #expect(v2Init == .skew(serverVersion: 2))

        let v2NoProto = try decodeFrame(#"{"type":"init"}"#)
        #expect(v2NoProto == .skew(serverVersion: 2))

        let helloV3 = try decodeFrame(#"{"type":"hello","protocol":{"version":3}}"#)
        #expect(helloV3 == .skew(serverVersion: 3))

        let helloV5 = try decodeFrame(#"{"type":"hello","protocol":{"version":5}}"#)
        #expect(helloV5 == .skew(serverVersion: 5))

        let unknown = try decodeFrame(#"{"type":"telemetry_ping","seq":7}"#)
        #expect(unknown == .unknown(type: "telemetry_ping"))

        let missingType = try decodeFrame(#"{"foo":"bar"}"#)
        #expect(missingType == .unknown(type: ""))
    }

    // MARK: - ClientMessage encoding (matches crates/unleashd-server/src/ws.rs)

    @Test("ClientMessage encodes snake_case type and camelCase fields matching ws.rs")
    func clientMessageEncoding() throws {
        let createMsg = ClientMessage.createConversation(
            commandId: "cmd_1",
            conversationId: "conv_1",
            workingDirectory: "/repo",
            config: ConversationConfig(provider: "claude", model: .default, reasoning: .default),
            initialMessage: "Hello",
            kind: .chat
        )
        #expect(createMsg.commandId == "cmd_1")
        let createObj = try encodeJSONObject(createMsg)
        #expect(createObj["type"] as? String == "create_conversation")
        #expect(createObj["commandId"] as? String == "cmd_1")
        #expect(createObj["conversationId"] as? String == "conv_1")
        #expect(createObj["workingDirectory"] as? String == "/repo")
        #expect(createObj["initialMessage"] as? String == "Hello")
        #expect((createObj["kind"] as? [String: Any])?["t"] as? String == "chat")

        let cfgMsg = ClientMessage.setConversationConfig(
            commandId: "cmd_2",
            conversationId: "conv_1",
            expectedRevision: 3,
            patch: .setReasoning(reasoning: .explicit(effort: "high"))
        )
        #expect(cfgMsg.commandId == "cmd_2")
        let cfgObj = try encodeJSONObject(cfgMsg)
        #expect(cfgObj["type"] as? String == "set_conversation_config")
        #expect(cfgObj["expectedRevision"] as? Int == 3)
        let patchObj = try #require(cfgObj["patch"] as? [String: Any])
        #expect(patchObj["kind"] as? String == "set_reasoning")
        #expect((patchObj["reasoning"] as? [String: Any])?["effort"] as? String == "high")

        let stopObj = try encodeJSONObject(.stopConversation(conversationId: "conv_1"))
        #expect(stopObj["type"] as? String == "stop_conversation")
        #expect(stopObj["conversationId"] as? String == "conv_1")
        #expect(ClientMessage.stopConversation(conversationId: "conv_1").commandId == nil)

        let deleteObj = try encodeJSONObject(.deleteConversation(conversationId: "conv_1"))
        #expect(deleteObj["type"] as? String == "delete_conversation")

        let doneObj = try encodeJSONObject(.setConversationDone(conversationId: "conv_1", done: true))
        #expect(doneObj["type"] as? String == "set_conversation_done")
        #expect(doneObj["done"] as? Bool == true)

        let queueObj = try encodeJSONObject(.queueMessage(commandId: "cmd_3", conversationId: "conv_1", content: "Hi"))
        #expect(queueObj["type"] as? String == "queue_message")
        #expect(queueObj["commandId"] as? String == "cmd_3")
        #expect(queueObj["content"] as? String == "Hi")

        let interruptObj = try encodeJSONObject(.interruptAndSend(commandId: "cmd_4", conversationId: "conv_1", content: "Stop!"))
        #expect(interruptObj["type"] as? String == "interrupt_and_send")
        #expect(interruptObj["commandId"] as? String == "cmd_4")

        let cancelObj = try encodeJSONObject(.cancelQueuedMessage(conversationId: "conv_1", messageId: "m1"))
        #expect(cancelObj["type"] as? String == "cancel_queued_message")
        #expect(cancelObj["messageId"] as? String == "m1")

        let clearObj = try encodeJSONObject(.clearQueue(conversationId: "conv_1"))
        #expect(clearObj["type"] as? String == "clear_queue")

        let promoteObj = try encodeJSONObject(.promoteQueuedMessage(conversationId: "conv_1", messageId: "m2"))
        #expect(promoteObj["type"] as? String == "promote_queued_message")
        #expect(promoteObj["messageId"] as? String == "m2")
    }

    // MARK: - classifySocketClose

    @Test("classifySocketClose distinguishes outdated, skew, and dropped")
    func socketCloseClassification() {
        #expect(classifySocketClose(code: 4426, reason: "protocol 5") == .outdated(serverVersion: 5))
        #expect(classifySocketClose(code: 4426, reason: "protocol 4") == .skew(serverVersion: 4))
        #expect(classifySocketClose(code: 4426, reason: "protocol 3") == .skew(serverVersion: 3))
        #expect(classifySocketClose(code: 4426, reason: "unknown") == .skew(serverVersion: 0))
        #expect(classifySocketClose(code: 1000, reason: "protocol 5") == .dropped)
        #expect(classifySocketClose(code: 1006, reason: "") == .dropped)
    }
}
