import Foundation
import GRDB
import Testing
@testable import LetterboxCore

struct CachedMessageRowTests {
    private func message(_ id: String, configure: (inout CachedMessage) -> Void) -> CachedMessage {
        var message = CachedMessage(accountID: "personal", message: GmailMessage(id: id, threadId: "t1", labelIds: []))
        configure(&message)
        return message
    }

    @Test func messagesReadBackAsTheyWereWritten() throws {
        let cache = try MailCache.inMemory()
        let full = message("m1") {
            $0.labelIDs = ["INBOX", "UNREAD", "Label_7"]
            $0.date = Date(timeIntervalSince1970: 1_797_000_000.25)
            $0.from = EmailAddress(name: "Zoë \"Zed\" Example", address: "zoe@example.com")
            $0.to = [EmailAddress(name: nil, address: "a@example.com"), EmailAddress(name: "", address: "b@example.com")]
            $0.cc = [EmailAddress(name: "Ünïcode 名前", address: "c@example.com")]
            $0.subject = "Re: \\ backslash and \"quotes\""
            $0.snippet = "Line one\nline two"
            $0.fromName = "Zoë \"Zed\" Example"
            $0.fromAddress = "zoe@example.com"
            $0.rfcMessageID = "<abc@example.com>"
            $0.hasAttachment = true
        }
        let bare = message("m2") {
            $0.from = nil
            $0.rfcMessageID = nil
        }
        try cache.writer.write { db in
            try full.save(db)
            try bare.save(db)
        }
        let read = try cache.writer.read { db in try CachedMessage.order(Column("messageID")).fetchAll(db) }
        #expect(read == [full, bare])
    }
}
