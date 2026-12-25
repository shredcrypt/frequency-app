import Foundation

struct Account: Identifiable, Hashable {
    let id: Int64
    let network: String
    let remoteID: String
    let displayName: String
    let space: String
    let enabled: Bool
    let state: String
    let stateDetail: String
}
