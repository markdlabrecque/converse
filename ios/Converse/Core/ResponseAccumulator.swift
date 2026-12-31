import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ResponseError: Error { case invalid }

/// What one valid frame means. Audio is handed on as it arrives, not kept.
enum ResponseEvent: Equatable {
    case sentence
    case audio(Data)
    case done
    /// Speech failed after some of the reply's audio was sent: the reply was cut short.
    case failed
    case historyFull
    /// The server stopped the reply after the phone reported what it heard.
    case cancelled
    /// A short line about the agent's progress, to speak while the reply is awaited.
    case status(String)
}

/// Validates the frames of a single response, in order. Holds counts only, never audio.
/// Discarded on completion or disconnect.
struct ResponseAccumulator {
    /// Sentences received so far. Audio always belongs to the last one.
    private(set) var sentences = 0
    private var chunksInSentence = 0
    private var chunks = 0
    private var audioBytes = 0
    private var completed = false
    /// `agent.done` arrived. Only one `history.full` may follow it.
    private(set) var finishedReply = false
    private var lateHistoryFull = false
    /// The phone sent its heard report for this reply. Only then may `agent.cancelled` arrive.
    private var reported = false

    mutating func heardReported() { reported = true }

    mutating func consume(_ frame: URLSessionWebSocketTask.Message) throws -> ResponseEvent {
        guard !completed || (finishedReply && !lateHistoryFull), case .string(let text) = frame, text.utf8.count <= 32768 else {
            throw ResponseError.invalid
        }
        let message = try JSONDecoder().decode(Message.self, from: Data(text.utf8))
        if finishedReply {
            // The reply was spoken but could not be stored: the conversation ends after it.
            guard message.type == "history.full", message.keys == ["type"] else { throw ResponseError.invalid }
            lateHistoryFull = true
            return .historyFull
        }
        switch message.type {
        case "agent.sentence":
            // Each sentence follows the previous one's audio.
            guard message.keys == ["type", "index", "text"], message.index == sentences,
                  sentences == 0 || chunksInSentence > 0,
                  let text = message.text, text.utf8.count <= 4096,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ResponseError.invalid
            }
            sentences += 1
            chunksInSentence = 0
            return .sentence
        case "agent.status":
            // Allowed any time before the response completes; it changes no counts.
            guard message.keys == ["type", "text"], let text = message.text, (1...80).contains(text.count),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ResponseError.invalid }
            return .status(text)
        case "history.full":
            guard sentences == 0, message.keys == ["type"] else { throw ResponseError.invalid }
            completed = true
            return .historyFull
        case "agent.audio":
            guard sentences > 0, message.keys == ["type", "sequence", "sentence", "data"],
                  message.sentence == sentences - 1, message.sequence == chunks, let encoded = message.data,
                  let data = Data(base64Encoded: encoded), !data.isEmpty,
                  data.count <= 16384, data.count.isMultiple(of: 2),
                  audioBytes + data.count <= 8 * 1024 * 1024 else { throw ResponseError.invalid }
            audioBytes += data.count
            chunks += 1
            chunksInSentence += 1
            return .audio(data)
        case "agent.done":
            guard sentences > 0, message.keys == ["type", "sentences", "chunks"],
                  message.sentences == sentences, message.chunks == chunks, chunksInSentence > 0 else {
                throw ResponseError.invalid
            }
            completed = true
            finishedReply = true
            return .done
        case "agent.failed":
            guard chunks > 0, message.keys == ["type"] else { throw ResponseError.invalid }
            completed = true
            return .failed
        case "agent.cancelled":
            guard reported, message.keys == ["type"] else { throw ResponseError.invalid }
            completed = true
            return .cancelled
        default: throw ResponseError.invalid
        }
    }

    private struct Message: Decodable {
        let type: String
        let text: String?
        let data: String?
        let sequence: Int?
        let chunks: Int?
        let index: Int?
        let sentence: Int?
        let sentences: Int?
        let keys: Set<String>
        private struct Key: CodingKey {
            let stringValue: String
            let intValue: Int? = nil
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            keys = Set(container.allKeys.map(\.stringValue))
            type = try container.decode(String.self, forKey: Key(stringValue: "type")!)
            text = try container.decodeIfPresent(String.self, forKey: Key(stringValue: "text")!)
            data = try container.decodeIfPresent(String.self, forKey: Key(stringValue: "data")!)
            sequence = try container.decodeIfPresent(Int.self, forKey: Key(stringValue: "sequence")!)
            chunks = try container.decodeIfPresent(Int.self, forKey: Key(stringValue: "chunks")!)
            index = try container.decodeIfPresent(Int.self, forKey: Key(stringValue: "index")!)
            sentence = try container.decodeIfPresent(Int.self, forKey: Key(stringValue: "sentence")!)
            sentences = try container.decodeIfPresent(Int.self, forKey: Key(stringValue: "sentences")!)
        }
    }
}
