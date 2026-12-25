import Foundation

struct SendAsRecord: Hashable, Sendable {
    let accountID: Int64
    let email: String
    let displayName: String
    let isPrimary: Bool
}

/// One address a mail account can send from (primary address or Gmail send-as alias).
/// Each option stays paired with its owning `accountID` because Gmail only accepts a send-as
/// alias when sent through the account that verified it.
struct FromOption: Identifiable, Hashable, Sendable {
    let accountID: Int64
    let email: String
    let fromHeader: String
    let isPrimary: Bool

    var id: String { email }

    static func normalizedEmail(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lt = trimmed.lastIndex(of: "<"), let gt = trimmed.lastIndex(of: ">"), lt < gt {
            return String(trimmed[trimmed.index(after: lt)..<gt])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        }
        return trimmed.lowercased()
    }

    static func formatFromHeader(displayName: String, email: String) -> String {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return cleanEmail }
        if cleanName.contains(where: { "()<>[]:;@\\,.\"".contains($0) }) {
            let escaped = cleanName
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\" <\(cleanEmail)>"
        }
        return "\(cleanName) <\(cleanEmail)>"
    }

    static func parseSendAsList(_ raw: Any?, accountID: Int64) -> [SendAsRecord] {
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            guard let email = (d["sendAsEmail"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !email.isEmpty else { return nil }
            let status = (d["verificationStatus"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard status != "pending" else { return nil }
            let name = (d["displayName"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isPrimary = d["isPrimary"] as? Bool ?? false
            return SendAsRecord(accountID: accountID, email: email, displayName: name, isPrimary: isPrimary)
        }
    }

    /// Builds the Picker's selectable `From` options: all enabled account primary addresses first,
    /// followed by verified send-as aliases from every Gmail account deduplicated by normalized
    /// lowercase email, plus a fallback entry if the active draft's address isn't loaded yet.
    static func buildOptions(accounts: [Account],
                             aliasesByAccount: [Int64: [SendAsRecord]],
                             selectedAccountID: Int64,
                             selectedFrom: String) -> [FromOption] {
        var options: [FromOption] = []
        var seenEmails = Set<String>()

        for acct in accounts {
            let norm = normalizedEmail(acct.remoteID)
            guard !norm.isEmpty, seenEmails.insert(norm).inserted else { continue }
            options.append(FromOption(
                accountID: acct.id,
                email: norm,
                fromHeader: acct.remoteID.trimmingCharacters(in: .whitespacesAndNewlines),
                isPrimary: true
            ))
        }

        var aliases: [FromOption] = []
        for acct in accounts where acct.network == "gmail" {
            for rec in aliasesByAccount[acct.id] ?? [] {
                let norm = normalizedEmail(rec.email)
                guard !norm.isEmpty, seenEmails.insert(norm).inserted else { continue }
                aliases.append(FromOption(
                    accountID: acct.id,
                    email: norm,
                    fromHeader: formatFromHeader(displayName: rec.displayName, email: rec.email),
                    isPrimary: false
                ))
            }
        }
        aliases.sort { $0.fromHeader.localizedCaseInsensitiveCompare($1.fromHeader) == .orderedAscending }
        options.append(contentsOf: aliases)

        let trimmedFrom = selectedFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeEmail: String
        if !trimmedFrom.isEmpty {
            activeEmail = normalizedEmail(trimmedFrom)
        } else if let acct = accounts.first(where: { $0.id == selectedAccountID }) {
            activeEmail = normalizedEmail(acct.remoteID)
        } else {
            activeEmail = ""
        }
        if !activeEmail.isEmpty, !seenEmails.contains(activeEmail) {
            options.append(FromOption(
                accountID: selectedAccountID,
                email: activeEmail,
                fromHeader: trimmedFrom.isEmpty ? activeEmail : trimmedFrom,
                isPrimary: false
            ))
        }
        return options
    }
}

/// Session-scoped cache of fetched Gmail send-as records per account so subsequent composers and
/// `compose(.reply)` immediately know the user's aliases while still refreshing on open.
@MainActor
final class MailAliasStore {
    static let shared = MailAliasStore()
    var byAccount: [Int64: [SendAsRecord]] = [:]

    func aliasOptions(for accountID: Int64, primaryEmail: String) -> [FromOption] {
        let primaryNorm = FromOption.normalizedEmail(primaryEmail)
        var seen = Set<String>()
        if !primaryNorm.isEmpty { seen.insert(primaryNorm) }
        var out: [FromOption] = []
        for rec in byAccount[accountID] ?? [] {
            let norm = FromOption.normalizedEmail(rec.email)
            guard !norm.isEmpty, seen.insert(norm).inserted else { continue }
            out.append(FromOption(
                accountID: accountID,
                email: norm,
                fromHeader: FromOption.formatFromHeader(displayName: rec.displayName, email: rec.email),
                isPrimary: false
            ))
        }
        return out
    }
}
