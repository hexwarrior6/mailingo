import EmailCore
import Foundation
import XCTest

final class EmailHeaderMetadataTests: XCTestCase {

    func testParsesQuotedDisplayNameAndMultipleRecipients() {
        let date = Date(timeIntervalSince1970: 1_735_440_000)
        let meta = EmailHeaderMetadata.parse(
            rawFrom: "  \"Alex Chen\" <alex@example.com>  ",
            rawTo: "Taylor Swift <taylor@example.com>, team@example.com",
            rawCc: "  ops@example.com  ",
            date: date,
            messageID: "msg-1"
        )

        XCTAssertEqual(meta.senderName, "Alex Chen")
        XCTAssertEqual(meta.senderAddress, "alex@example.com")
        XCTAssertEqual(meta.rawFrom, "\"Alex Chen\" <alex@example.com>")
        XCTAssertEqual(meta.recipientDisplay, "Taylor Swift、team@example.com")
        XCTAssertEqual(meta.rawCc, "ops@example.com")
        XCTAssertEqual(meta.date, date)
        XCTAssertEqual(meta.initials, "AC")
        XCTAssertEqual(meta.messageID, "msg-1")
    }

    func testHandlesBareEmailAndAngleBracketOnlyMailbox() {
        let bare = EmailHeaderMetadata.parse(rawFrom: "noreply@service.io", rawTo: "", rawCc: "", date: nil)
        XCTAssertEqual(bare.senderName, "noreply@service.io")
        XCTAssertEqual(bare.senderAddress, "noreply@service.io")
        XCTAssertEqual(bare.initials, "NI")

        let angleOnly = EmailHeaderMetadata.parse(rawFrom: "<billing@vendor.org>", rawTo: "", rawCc: "", date: nil)
        XCTAssertEqual(angleOnly.senderName, "billing@vendor.org")
        XCTAssertEqual(angleOnly.senderAddress, "billing@vendor.org")
    }

    func testUsesFirstCharacterForCJKSenderInitials() {
        let meta = EmailHeaderMetadata.parse(
            rawFrom: "张三 <zhangsan@example.cn>",
            rawTo: "李四 <lisi@example.cn>",
            rawCc: "",
            date: nil
        )
        XCTAssertEqual(meta.senderName, "张三")
        XCTAssertEqual(meta.recipientDisplay, "李四")
        XCTAssertEqual(meta.initials, "张")
    }

    func testEmptySenderFallsBackToQuestionMarkInitial() {
        let meta = EmailHeaderMetadata.parse(rawFrom: "   ", rawTo: "  ", rawCc: "", date: nil)
        XCTAssertEqual(meta.senderName, "")
        XCTAssertEqual(meta.senderAddress, "")
        XCTAssertEqual(meta.recipientDisplay, "")
        XCTAssertEqual(meta.initials, "?")
    }
}
