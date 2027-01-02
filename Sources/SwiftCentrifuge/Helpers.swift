//
//  Helpers.swift
//  SwiftCentrifuge
//
//  Created by Alexander Emelin on 05/01/2019.
//  Copyright © 2019 Alexander Emelin. All rights reserved.
//

import Foundation
import SwiftProtobuf

struct CentrifugeDisconnectOptionsV1: Decodable {
    var reason: String
    var reconnect: Bool
}

struct CentrifugeDisconnectOptions {
    var code: UInt32
    var reason: String
    var reconnect: Bool
}

struct CentrifugeResolveData {
    var error: Error?
    var reply: Centrifugal_Centrifuge_Protocol_Reply?
}

public struct StreamPosition {
    public init(offset: UInt64 = 0, epoch: String = "") {
        self.offset = offset
        self.epoch = epoch
    }
    
    var offset: UInt64 = 0
    var epoch: String = ""
}

// Maximum number of bytes we accept for a message length varint. Nine bytes
// carry 63 bits, so the decoded value always fits into a non-negative Int –
// longer prefixes are malformed for a length and are rejected instead of being
// silently wrapped around.
private let maxVarintLengthBytes = 9

// Helper function to decode a varint.
func readVarint(from data: Data) throws -> (value: Int, length: Int) {
    var value = 0
    var length = 0
    for byte in data {
        guard length < maxVarintLengthBytes else {
            throw ProtobufDecodeError.failedToReadVarintLengthPrefix
        }
        value |= Int(byte & 0x7F) << (7 * length)
        length += 1
        if (byte & 0x80) == 0 {
            return (value, length)
        }
    }
    throw ProtobufDecodeError.failedToReadVarintLengthPrefix
}

enum ProtobufDecodeError: Error {
    case unexpectedTextFrame
    case failedToReadVarintLengthPrefix
    case notEnoughDataForMessage
    case failedToParseMessage(Error)
}

internal enum CentrifugeSerializer {
    static func serializeCommands(commands: [Centrifugal_Centrifuge_Protocol_Command]) throws -> Data {
        let stream = OutputStream.toMemory()
        stream.open()
        for command in commands {
            try BinaryDelimited.serialize(message: command, to: stream)
        }
        stream.close()
        return stream.property(forKey: .dataWrittenToMemoryStreamKey) as! Data
    }
    
    // Note, not using BinaryDelimited.parse to work with all Protobuf versions - SwiftProtobuf 1.27.0
    // introduced noBytesAvailable error which was not available before.
    static func deserializeCommands(data: Data) throws -> [Centrifugal_Centrifuge_Protocol_Reply] {
        var replies = [Centrifugal_Centrifuge_Protocol_Reply]()
        try deserializeCommands(data: data, into: &replies)
        return replies
    }

    /// When it throws, `replies` has those before the data that can't be decoded.
    static func deserializeCommands(data: Data, into replies: inout [Centrifugal_Centrifuge_Protocol_Reply]) throws {
        var currentIndex = data.startIndex

        while currentIndex < data.endIndex {
            // Read the varint length prefix.
            let remainingData = data[currentIndex...]
            let (messageLength, lengthBytes) = try readVarint(from: remainingData)
            // Ensure there is enough data left. Written as a subtraction (instead of
            // comparing currentIndex + totalLength with endIndex) so that a bogus
            // length coming from the wire can not overflow the addition.
            guard messageLength <= data.endIndex - currentIndex - lengthBytes else {
                throw ProtobufDecodeError.notEnoughDataForMessage
            }
            // Calculate the total length of the message (varint length prefix + message data).
            let totalLength = lengthBytes + messageLength
            // Extract the message data.
            let messageData = data[(currentIndex + lengthBytes)..<(currentIndex + totalLength)]
            // Parse the Protobuf message payload to Centrifuge Reply.
            do {
                let reply = try Centrifugal_Centrifuge_Protocol_Reply(serializedBytes: messageData)
                replies.append(reply)
            } catch {
                throw ProtobufDecodeError.failedToParseMessage(error)
            }
            // Move to the next message.
            currentIndex += totalLength
        }
    }
}

func assertIsOnQueue(_ queue: DispatchQueue) {
#if DEBUG
    if #available(macOS 10.12, iOS 10.0, watchOS 3.0, tvOS 10.0, *) {
        dispatchPrecondition(condition: .onQueue(queue))
    }
#endif
}

/// Lets only the first of several calls through. The completion handlers given to
/// app callbacks (token and state getters) may be called more than once, from any
/// thread; only the first call counts.
final class CallOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var called = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if called { return false }
        called = true
        return true
    }
}
