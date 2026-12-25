import Contacts
import Foundation

/// Phone/email → contact name, so chats show "Mom" instead of +1 555….
/// Keys are normalized (last 10 digits for phones, lowercase for email) to keep the map small.
final class ContactsIndex {
    private var byKey: [String: (full: String, short: String)] = [:]
    private var loaded = false

    func load() {
        guard !loaded else { return }
        loaded = true
        let store = CNContactStore()
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactOrganizationNameKey,
                    CNContactPhoneNumbersKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
        let fetch = {
            let req = CNContactFetchRequest(keysToFetch: keys)
            req.unifyResults = true
            try? store.enumerateContacts(with: req) { c, _ in
                let full = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
                let name = !full.isEmpty ? full : (!c.nickname.isEmpty ? c.nickname : c.organizationName)
                guard !name.isEmpty else { return }
                let short = !c.givenName.isEmpty ? c.givenName : name
                for p in c.phoneNumbers { self.byKey[Self.key(p.value.stringValue)] = (name, short) }
                for e in c.emailAddresses { self.byKey[Self.key(e.value as String)] = (name, short) }
            }
        }
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized:
            fetch()
        case .notDetermined:
            let sem = DispatchSemaphore(value: 0)
            store.requestAccess(for: .contacts) { ok, _ in if ok { fetch() }; sem.signal() }
            _ = sem.wait(timeout: .now() + 60)
        default:
            break
        }
    }

    static func key(_ handle: String) -> String {
        if handle.contains("@") { return handle.lowercased() }
        let digits = handle.filter(\.isNumber)
        return String(digits.suffix(10))
    }

    func name(for handle: String) -> String {
        guard !handle.isEmpty else { return "" }
        return byKey[Self.key(handle)]?.full ?? Self.pretty(handle)
    }

    func shortName(for handle: String) -> String {
        byKey[Self.key(handle)]?.short ?? Self.pretty(handle)
    }

    private static func pretty(_ handle: String) -> String { handle }
}

extension ContactsIndex {
    /// Writes the contact's thumbnail photo (from macOS Contacts) to `dir` and returns its path, or "".
    func avatar(for handle: String, dir: String) -> String {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return "" }
        let store = CNContactStore()
        let keys = [CNContactThumbnailImageDataKey, CNContactImageDataAvailableKey] as [CNKeyDescriptor]
        let predicate: NSPredicate = handle.contains("@")
            ? CNContact.predicateForContacts(matchingEmailAddress: handle)
            : CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: handle))
        guard let c = (try? store.unifiedContacts(matching: predicate, keysToFetch: keys))?.first(where: { $0.imageDataAvailable }),
              let data = c.thumbnailImageData else { return "" }
        let name = String(ContactsIndex.key(handle).unicodeScalars.map { $0.isASCII && (CharacterSet.alphanumerics.contains($0)) ? Character($0) : "_" })
        let path = dir + "/im-" + name + ".jpg"
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil ? path : ""
    }
}
