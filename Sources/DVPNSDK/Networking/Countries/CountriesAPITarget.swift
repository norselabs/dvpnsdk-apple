//
//  CountriesAPITarget.swift
//  DVPNSDK
//

import Foundation

enum CountriesAPITarget {
    case countries(params: ServerParameters, includeLocked: Bool)
    case country(countryID: String)
    case cities(countryID: String, params: ServerParameters)
    /// A page of `NodeCatalogClient.cityServersPageSize` servers from `offset` (a negative one counts as 0).
    case cityServers(cityID: String, params: ServerParameters, offset: Int)
}

extension CountriesAPITarget: APITarget {
    var method: HTTPMethod { .get }

    var path: String {
        switch self {
        case .countries:
            return "/country"
        case let .country(id):
            return "/country/\(id)"
        case let .cities(countryID, _):
            return "/country/\(countryID)/city"
        case let .cityServers(cityID, _, _):
            return "/city/\(cityID)/server"
        }
    }

    var payload: RequestPayload {
        switch self {
        case let .countries(params, includeLocked):
            return .query(params.queryItems + (includeLocked ? [URLQueryItem(name: "locked", value: "true")] : []))
        case let .cities(_, params):
            return .query(params.queryItems)
        case let .cityServers(_, params, offset):
            return .query(params.queryItems + [
                URLQueryItem(name: "limit", value: String(NodeCatalogClient.cityServersPageSize)),
                URLQueryItem(name: "offset", value: String(max(0, offset))),
            ])
        case .country:
            return .none
        }
    }
}
