import XCTest

/// The composer's From list must show a verified Gmail send-as alias even when that alias belongs
/// to a Gmail account other than the one selected. This is the bug that hid
/// sam@example.com: Gmail listed it on account 5 while the composer only asked account 2.
@MainActor
final class FromOptionTests: XCTestCase {
    private func account(_ id: Int64, _ email: String, network: String = "gmail") -> Account {
        Account(id: id, network: network, remoteID: email, displayName: "",
                space: "personal", enabled: true, state: "ok", stateDetail: "")
    }

    private func sendAs(_ id: Int64, _ email: String, name: String = "") -> SendAsRecord {
        SendAsRecord(accountID: id, email: email, displayName: name, isPrimary: false)
    }

    func testAliasFromAnotherGmailAccountIsOffered() {
        let accounts = [account(2, "main@example.com"),
                        account(5, "second@example.com")]
        let aliases: [Int64: [SendAsRecord]] = [5: [sendAs(5, "sam@example.com", name: "Sam")]]

        let options = FromOption.buildOptions(accounts: accounts,
                                              aliasesByAccount: aliases,
                                              selectedAccountID: 2,
                                              selectedFrom: "")

        let emails = options.map(\.email)
        XCTAssertTrue(emails.contains("sam@example.com"))
        // The alias stays paired with the account that verified it, not the selected one.
        XCTAssertEqual(options.first { $0.email == "sam@example.com" }?.accountID, 5)
        XCTAssertFalse(options.first { $0.email == "sam@example.com" }?.isPrimary ?? true)
    }

    func testPrimaryAddressesComeFirstAndAliasesFollow() {
        let accounts = [account(1, "one@gmail.com"), account(2, "two@gmail.com")]
        let aliases: [Int64: [SendAsRecord]] = [2: [sendAs(2, "alias@example.com")]]

        let options = FromOption.buildOptions(accounts: accounts,
                                              aliasesByAccount: aliases,
                                              selectedAccountID: 1,
                                              selectedFrom: "")

        XCTAssertEqual(options.map(\.email), ["one@gmail.com", "two@gmail.com", "alias@example.com"])
        XCTAssertEqual(options.filter(\.isPrimary).count, 2)
    }

    func testTheSameAliasIsOnlyOfferedOnce() {
        let accounts = [account(1, "one@gmail.com"), account(2, "two@gmail.com")]
        let aliases: [Int64: [SendAsRecord]] = [
            1: [sendAs(1, "Shared@Profile 2.xyz")],
            2: [sendAs(2, "shared@example.com")],
        ]

        let options = FromOption.buildOptions(accounts: accounts,
                                              aliasesByAccount: aliases,
                                              selectedAccountID: 1,
                                              selectedFrom: "")

        XCTAssertEqual(options.filter { $0.email == "shared@example.com" }.count, 1)
    }

    func testAnAliasThatMatchesAPrimaryIsNotRepeated() {
        let accounts = [account(1, "one@gmail.com"), account(2, "two@gmail.com")]
        let aliases: [Int64: [SendAsRecord]] = [2: [sendAs(2, "ONE@gmail.com")]]

        let options = FromOption.buildOptions(accounts: accounts,
                                              aliasesByAccount: aliases,
                                              selectedAccountID: 1,
                                              selectedFrom: "")

        XCTAssertEqual(options.map(\.email), ["one@gmail.com", "two@gmail.com"])
    }

    func testAliasesFromNonGmailAccountsAreIgnored() {
        let accounts = [account(1, "one@example.com", network: "imap")]
        let aliases: [Int64: [SendAsRecord]] = [1: [sendAs(1, "wrong@example.com")]]

        let options = FromOption.buildOptions(accounts: accounts,
                                              aliasesByAccount: aliases,
                                              selectedAccountID: 1,
                                              selectedFrom: "")

        XCTAssertEqual(options.map(\.email), ["one@example.com"])
    }

    func testTheDraftsOwnAddressIsKeptEvenBeforeAliasesLoad() {
        let accounts = [account(1, "one@gmail.com")]

        let options = FromOption.buildOptions(accounts: accounts,
                                              aliasesByAccount: [:],
                                              selectedAccountID: 1,
                                              selectedFrom: "sam@example.com")

        XCTAssertEqual(options.map(\.email), ["one@gmail.com", "sam@example.com"])
        XCTAssertEqual(options.last?.fromHeader, "sam@example.com")
    }

    func testPendingSendAsAddressesAreNotOffered() {
        let raw: [[String: Any]] = [
            ["sendAsEmail": "ok@example.com", "verificationStatus": "accepted", "displayName": "OK"],
            ["sendAsEmail": "waiting@example.com", "verificationStatus": "pending"],
            ["sendAsEmail": "  ", "verificationStatus": "accepted"],
        ]

        let records = FromOption.parseSendAsList(raw, accountID: 5)

        XCTAssertEqual(records.map(\.email), ["ok@example.com"])
        XCTAssertEqual(records.first?.accountID, 5)
    }

    func testStoreAliasOptionsSkipThePrimaryAddress() {
        let store = MailAliasStore()
        store.byAccount = [5: [sendAs(5, "one@gmail.com"), sendAs(5, "alias@example.com")]]

        let options = store.aliasOptions(for: 5, primaryEmail: "one@gmail.com")

        XCTAssertEqual(options.map(\.email), ["alias@example.com"])
    }
}
