//
//  Country.swift
//  DVPNSDK
//

import Foundation

public struct Country: Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let code: String
    public let serversAvailable: Int
    /// The backend marks this country as locked for the device: only `NodeCatalogClient.countriesIncludingLocked`
    /// lists one. False everywhere else.
    public let isLocked: Bool

    public init(id: String, name: String, code: String, serversAvailable: Int, isLocked: Bool = false) {
        self.id = id
        self.name = name
        self.code = code
        self.serversAvailable = serversAvailable
        self.isLocked = isLocked
    }
}

extension Country: Codable {
    enum CodingKeys: String, CodingKey {
        case id
        case name
        case code
        case serversAvailable = "servers_available"
        case isLocked = "is_locked"
    }

    /// A country stored by an earlier version, or sent without the mark, is not locked.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        code = try container.decode(String.self, forKey: .code)
        serversAvailable = try container.decode(Int.self, forKey: .serversAvailable)
        isLocked = try container.decodeIfPresent(Bool.self, forKey: .isLocked) ?? false
    }
}
