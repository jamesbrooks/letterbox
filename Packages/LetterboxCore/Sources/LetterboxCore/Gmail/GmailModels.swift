import Foundation

public struct GmailProfile: Codable, Sendable, Equatable {
    public var emailAddress: String
    public var historyId: String
}

public struct GmailLabel: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var type: String?
    public var labelListVisibility: String?

    public init(id: String, name: String, type: String? = "user", labelListVisibility: String? = nil) {
        self.id = id
        self.name = name
        self.type = type
        self.labelListVisibility = labelListVisibility
    }
}

public struct GmailHeader: Codable, Sendable, Equatable {
    public var name: String
    public var value: String
}

public struct GmailBody: Codable, Sendable, Equatable {
    public var attachmentId: String?
    public var size: Int?
    public var data: String?
}

public struct GmailPart: Codable, Sendable, Equatable {
    public var partId: String?
    public var mimeType: String?
    public var filename: String?
    public var headers: [GmailHeader]?
    public var body: GmailBody?
    public var parts: [GmailPart]?

    public init(partId: String? = nil, mimeType: String?, filename: String? = nil, headers: [GmailHeader]? = nil, body: GmailBody? = nil, parts: [GmailPart]? = nil) {
        self.partId = partId
        self.mimeType = mimeType
        self.filename = filename
        self.headers = headers
        self.body = body
        self.parts = parts
    }

    public func header(_ name: String) -> String? {
        headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

public struct GmailMessage: Codable, Sendable, Equatable {
    public var id: String
    public var threadId: String
    public var labelIds: [String]?
    public var snippet: String?
    public var historyId: String?
    public var internalDate: String?
    public var sizeEstimate: Int?
    public var payload: GmailPart?
    public var raw: String?

    public init(id: String, threadId: String, labelIds: [String]? = nil, snippet: String? = nil, historyId: String? = nil, internalDate: String? = nil, payload: GmailPart? = nil) {
        self.id = id
        self.threadId = threadId
        self.labelIds = labelIds
        self.snippet = snippet
        self.historyId = historyId
        self.internalDate = internalDate
        self.payload = payload
    }

    public var date: Date {
        Date(timeIntervalSince1970: (Double(internalDate ?? "") ?? 0) / 1000)
    }
}

public struct GmailThread: Codable, Sendable, Equatable {
    public var id: String
    public var historyId: String?
    public var snippet: String?
    public var messages: [GmailMessage]?
}

public struct MessageRef: Codable, Sendable, Equatable {
    public var id: String
    public var threadId: String
}

public struct MessageList: Codable, Sendable, Equatable {
    public var messages: [MessageRef]?
    public var nextPageToken: String?
}

public struct ThreadList: Codable, Sendable, Equatable {
    public var threads: [GmailThread]?
    public var nextPageToken: String?
}

public struct LabelCounts: Codable, Sendable, Equatable {
    public var id: String
    public var threadsUnread: Int?
    public var threadsTotal: Int?
}

public struct LabelList: Codable, Sendable {
    public var labels: [GmailLabel]?
}

public struct HistoryList: Codable, Sendable, Equatable {
    public var history: [HistoryRecord]?
    public var nextPageToken: String?
    public var historyId: String
}

public struct HistoryRecord: Codable, Sendable, Equatable {
    public struct Added: Codable, Sendable, Equatable {
        public var message: GmailMessage
    }

    public struct LabelChange: Codable, Sendable, Equatable {
        public var message: GmailMessage
        public var labelIds: [String]
    }

    public var id: String
    public var messagesAdded: [Added]?
    public var messagesDeleted: [Added]?
    public var labelsAdded: [LabelChange]?
    public var labelsRemoved: [LabelChange]?

    public init(id: String, messagesAdded: [Added]? = nil, messagesDeleted: [Added]? = nil, labelsAdded: [LabelChange]? = nil, labelsRemoved: [LabelChange]? = nil) {
        self.id = id
        self.messagesAdded = messagesAdded
        self.messagesDeleted = messagesDeleted
        self.labelsAdded = labelsAdded
        self.labelsRemoved = labelsRemoved
    }
}

public struct GmailAttachment: Codable, Sendable {
    public var size: Int?
    public var data: String
}

struct GmailErrorBody: Codable {
    struct Detail: Codable {
        var code: Int?
        var message: String?
        var errors: [Reason]?
    }

    struct Reason: Codable {
        var reason: String?
    }

    var error: Detail
}
