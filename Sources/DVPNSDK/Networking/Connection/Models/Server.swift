//
//  Server.swift
//  DVPNSDK
//

// MARK: - Server

public struct Server: Equatable, Sendable {
    public let id: String
    public let countryID: String
    public let cityID: String
    public let name: String
    public let load: Double
    public let isAvailable: Bool
    /// The node type as the backend sent it; kept as a string, since a server is stored and read back leniently.
    public let serverProtocol: String
    /// The node's address on the network (`sentnode…`), when the backend sent one.
    public let address: String?
    /// Where the node is, in degrees: both nil for 0, 0, for a pair that was not sent, and for a value out of range.
    public let latitude: Double?
    public let longitude: Double?

    public var country: Country?

    public init(
        id: String,
        countryID: String,
        country: Country? = nil,
        cityID: String,
        load: Double = 0.5,
        name: String,
        isAvailable: Bool,
        serverProtocol: String,
        address: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil
    ) {
        self.id = id
        self.countryID = countryID
        self.country = country
        self.cityID = cityID
        self.name = name
        self.load = load
        self.isAvailable = isAvailable
        self.serverProtocol = serverProtocol
        self.address = address
        self.latitude = latitude
        self.longitude = longitude
    }
}

// MARK: - Node type

public extension Server {
    /// The node type the server serves, or nil for one this SDK does not know.
    var nodeType: NodeType? {
        NodeType(rawValue: serverProtocol.uppercased())
    }
}

// MARK: - Codable

extension Server: Codable {
    enum CodingKeys: String, CodingKey {
        case id
        case countryID = "country_id"
        case country
        case cityID = "city_id"
        case load
        case name
        case isAvailable = "is_available"
        case serverProtocol = "protocol"
        case address
        case latitude
        case longitude
    }

    /// The name is the node operator's text: it is kept as `String.displayName` shows it. Coordinates come as a
    /// pair: 0, 0, one out of range, one of them missing, or none (a server stored by an earlier version) reads as nil
    /// for both.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        countryID = try container.decode(String.self, forKey: .countryID)
        country = try container.decodeIfPresent(Country.self, forKey: .country)
        cityID = try container.decode(String.self, forKey: .cityID)
        load = try container.decode(Double.self, forKey: .load)
        name = try container.decode(String.self, forKey: .name).displayName
        isAvailable = try container.decode(Bool.self, forKey: .isAvailable)
        serverProtocol = try container.decode(String.self, forKey: .serverProtocol)
        address = try container.decodeIfPresent(String.self, forKey: .address)
        let latitude = try container.decodeIfPresent(Double.self, forKey: .latitude)
        let longitude = try container.decodeIfPresent(Double.self, forKey: .longitude)
        if let latitude, let longitude, latitude != 0 || longitude != 0, (-90 ... 90).contains(latitude), (-180 ... 180).contains(longitude) {
            self.latitude = latitude
            self.longitude = longitude
        } else {
            self.latitude = nil
            self.longitude = nil
        }
    }
}
