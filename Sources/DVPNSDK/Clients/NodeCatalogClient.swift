//
//  NodeCatalogClient.swift
//  DVPNSDK
//

import Dependencies
import Foundation

/// The countries, their cities and a city's servers that serve the node types asked for (at least one): countries and
/// cities most servers first, a city's servers by load, a page at a time; and one country by its ID.
public struct NodeCatalogClient: Sendable {
    /// The most servers `cityServers` returns at once; a shorter page is the city's last.
    public static let cityServersPageSize = 100

    public var country: @Sendable (_ id: String) async throws -> Country
    public var countries: @Sendable (_ nodeTypes: [NodeType]) async throws -> [Country]
    /// `countries`, followed by the locked countries, marked `isLocked`, in the same order.
    public var countriesIncludingLocked: @Sendable (_ nodeTypes: [NodeType]) async throws -> [Country]
    public var cities: @Sendable (_ countryID: String, _ nodeTypes: [NodeType]) async throws -> [City]
    /// A city's first `cityServersPageSize` servers: `cityServers` from offset 0.
    public var servers: @Sendable (_ cityID: String, _ nodeTypes: [NodeType]) async throws -> [Server]
    /// A page of a city's servers, `cityServersPageSize` at most, from `offset` (a negative one counts as 0).
    public var cityServers: @Sendable (_ cityID: String, _ nodeTypes: [NodeType], _ offset: Int) async throws -> [Server]

    public init(
        country: @escaping @Sendable (_ id: String) async throws -> Country,
        countries: @escaping @Sendable (_ nodeTypes: [NodeType]) async throws -> [Country],
        countriesIncludingLocked: @escaping @Sendable (_ nodeTypes: [NodeType]) async throws -> [Country],
        cities: @escaping @Sendable (_ countryID: String, _ nodeTypes: [NodeType]) async throws -> [City],
        servers: @escaping @Sendable (_ cityID: String, _ nodeTypes: [NodeType]) async throws -> [Server],
        cityServers: @escaping @Sendable (_ cityID: String, _ nodeTypes: [NodeType], _ offset: Int) async throws -> [Server]
    ) {
        self.country = country
        self.countries = countries
        self.countriesIncludingLocked = countriesIncludingLocked
        self.cities = cities
        self.servers = servers
        self.cityServers = cityServers
    }
}

// MARK: - Live

public extension NodeCatalogClient {
    /// Sends through `httpClient`; the live value uses the process's.
    static func live(httpClient: any HTTPClient) -> Self {
        @Sendable func fetch<T: Decodable & Sendable>(_ target: CountriesAPITarget, as _: T.Type) async throws -> T {
            try await httpClient.execute(APIRequest(target: target), as: DataResponse<T>.self).data
        }
        @Sendable func countries(_ nodeTypes: [NodeType], includeLocked: Bool) async throws -> [Country] {
            try await fetch(.countries(params: ServerParameters(nodeTypes: nodeTypes), includeLocked: includeLocked), as: [Country].self)
        }
        @Sendable func cityServers(_ cityID: String, _ nodeTypes: [NodeType], _ offset: Int) async throws -> [Server] {
            try await fetch(.cityServers(cityID: cityID, params: ServerParameters(nodeTypes: nodeTypes), offset: offset), as: [Server].self)
        }
        return Self(
            country: { try await fetch(.country(countryID: $0), as: Country.self) },
            countries: { try await countries($0, includeLocked: false) },
            countriesIncludingLocked: { try await countries($0, includeLocked: true) },
            cities: { try await fetch(.cities(countryID: $0, params: ServerParameters(nodeTypes: $1)), as: [City].self) },
            servers: { try await cityServers($0, $1, 0) },
            cityServers: cityServers
        )
    }
}

// MARK: - DependencyKey

extension NodeCatalogClient: DependencyKey {
    public static let liveValue = Self.live(httpClient: ProcessHTTPClient())

    public static let testValue = Self(
        country: unimplemented("NodeCatalogClient.country"),
        countries: unimplemented("NodeCatalogClient.countries"),
        countriesIncludingLocked: unimplemented("NodeCatalogClient.countriesIncludingLocked"),
        cities: unimplemented("NodeCatalogClient.cities"),
        servers: unimplemented("NodeCatalogClient.servers"),
        cityServers: unimplemented("NodeCatalogClient.cityServers")
    )

    public static let previewValue = Self(
        country: { _ in Country(id: "de", name: "Germany", code: "DE", serversAvailable: 3) },
        countries: { _ in
            [
                Country(id: "de", name: "Germany", code: "DE", serversAvailable: 3),
                Country(id: "ee", name: "Estonia", code: "EE", serversAvailable: 1),
            ]
        },
        countriesIncludingLocked: { _ in
            [
                Country(id: "de", name: "Germany", code: "DE", serversAvailable: 3),
                Country(id: "ee", name: "Estonia", code: "EE", serversAvailable: 1),
                Country(id: "jp", name: "Japan", code: "JP", serversAvailable: 2, isLocked: true),
            ]
        },
        cities: { countryID, _ in [City(id: "ber", countryID: countryID, name: "Berlin", serversAvailable: 3)] },
        servers: { cityID, _ in
            [Server(id: "srv-1", countryID: "de", cityID: cityID, load: 0.2, name: "Berlin 1", isAvailable: true, serverProtocol: "XRAY")]
        },
        cityServers: { cityID, _, offset in
            guard offset == 0 else { return [] }
            return [Server(id: "srv-1", countryID: "de", cityID: cityID, load: 0.2, name: "Berlin 1", isAvailable: true, serverProtocol: "XRAY")]
        }
    )
}

public extension DependencyValues {
    var nodeCatalog: NodeCatalogClient {
        get { self[NodeCatalogClient.self] }
        set { self[NodeCatalogClient.self] = newValue }
    }
}
