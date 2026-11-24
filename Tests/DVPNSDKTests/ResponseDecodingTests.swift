//
//  ResponseDecodingTests.swift
//  DVPNSDKTests
//

@testable import DVPNSDK
import Foundation
import Testing

/// The backend's wire format for the plain response models, pinned so decoder changes cannot move it.
struct ResponseDecodingTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    @Test
    func country() throws {
        let country = try decode(Country.self, #"{"id":"de","name":"Germany","code":"DE","servers_available":3,"is_locked":false}"#)
        #expect(country == Country(id: "de", name: "Germany", code: "DE", serversAvailable: 3))
    }

    /// A locked country keeps its mark through a stored copy; one without the mark (stored by an earlier version) is not
    /// locked.
    @Test
    func lockedCountry() throws {
        let locked = try decode(Country.self, #"{"id":"jp","name":"Japan","code":"JP","servers_available":2,"is_locked":true}"#)
        #expect(locked == Country(id: "jp", name: "Japan", code: "JP", serversAvailable: 2, isLocked: true))
        #expect(try JSONDecoder().decode(Country.self, from: JSONEncoder().encode(locked)) == locked)

        let unmarked = try decode(Country.self, #"{"id":"jp","name":"Japan","code":"JP","servers_available":2}"#)
        #expect(!unmarked.isLocked)
    }

    @Test
    func cityWithAndWithoutItsCountry() throws {
        let plain = try decode(City.self, #"{"id":"ber","country_id":"de","name":"Berlin","servers_available":2}"#)
        #expect(plain == City(id: "ber", countryID: "de", name: "Berlin", serversAvailable: 2))

        let json = #"""
        {"id":"ber","country_id":"de","name":"Berlin","servers_available":2,
         "country":{"id":"de","name":"Germany","code":"DE","servers_available":3}}
        """#
        let nested = try decode(City.self, json)
        #expect(nested.country == Country(id: "de", name: "Germany", code: "DE", serversAvailable: 3))
    }

    @Test
    func server() throws {
        let server = try decode(
            Server.self,
            #"{"id":"s1","country_id":"de","city_id":"ber","load":0.42,"name":"Berlin 1","is_available":true,"protocol":"XRAY"}"#
        )
        #expect(server == Server(id: "s1", countryID: "de", cityID: "ber", load: 0.42, name: "Berlin 1", isAvailable: true, serverProtocol: "XRAY"))
        #expect(server.country == nil)
        #expect(server.address == nil)
        #expect(server.latitude == nil && server.longitude == nil)
    }

    /// Coordinates come as a pair; 0, 0 reads as none, and a stored copy keeps them.
    @Test
    func serverCoordinates() throws {
        func server(_ coordinates: String) throws -> Server {
            try decode(
                Server.self,
                #"{"id":"s1","country_id":"de","city_id":"ber","load":0.4,"name":"B","is_available":true,"protocol":"XRAY""# + coordinates + "}"
            )
        }
        let berlin = try server(#","latitude":52.52,"longitude":13.405"#)
        #expect(berlin.latitude == 52.52 && berlin.longitude == 13.405)
        #expect(try JSONDecoder().decode(Server.self, from: JSONEncoder().encode(berlin)) == berlin)

        // On the equator or the prime meridian, one of them is 0; the range's ends are places too.
        let equator = try server(#","latitude":0,"longitude":-78.5"#)
        #expect(equator.latitude == 0 && equator.longitude == -78.5)
        let pole = try server(#","latitude":-90,"longitude":180"#)
        #expect(pole.latitude == -90 && pole.longitude == 180)

        let unknowns = [
            #","latitude":0,"longitude":0"#, #","latitude":50.1"#, #","latitude":null,"longitude":8.6"#,
            #","latitude":123.4,"longitude":8.6"#, #","latitude":50.1,"longitude":-180.5"#,
        ]
        for unknown in unknowns {
            let server = try server(unknown)
            #expect(server.latitude == nil && server.longitude == nil, "\(unknown)")
        }
    }

    @Test
    func serverWithItsNodeAddress() throws {
        let server = try decode(
            Server.self,
            #"{"id":"s1","country_id":"de","city_id":"ber","load":0.4,"name":"B","is_available":true,"protocol":"XRAY","address":"sentnode1a"}"#
        )
        #expect(server.address == "sentnode1a")
    }

    /// A node's or city's name loses format characters (bidi overrides that reorder the protocol shown after it) and
    /// control characters, and is cut to 100 characters.
    @Test
    func aNameKeepsNoFormatOrControlCharacterAndIsCut() throws {
        let tail = String(repeating: "x", count: 500)
        let serverJSON = try JSONSerialization.data(withJSONObject: [
            "id": "s1", "country_id": "de", "city_id": "ber", "load": 0.4, "is_available": true, "protocol": "XRAY",
            "name": "Official \u{202E}2YRETSYH\u{202C} node\u{0007}\u{0000}\n\(tail)",
        ])
        let server = try JSONDecoder().decode(Server.self, from: serverJSON)
        #expect(server.name == String("Official 2YRETSYH node\(tail)".prefix(100)))

        let city = try decode(City.self, #"{"id":"ber","country_id":"de","name":"Ber⁦lin\u0007","servers_available":2}"#)
        #expect(city.name == "Berlin")

        // A stored server reads back the same.
        #expect(try JSONDecoder().decode(Server.self, from: JSONEncoder().encode(server)) == server)

        // Combining marks stacked on one character count towards the cut: at most 400 scalars in all.
        let stacked = "Node " + "A" + String(repeating: "\u{0301}", count: 5000) + " B"
        let stackedCity = try JSONDecoder().decode(City.self, from: JSONSerialization.data(withJSONObject: [
            "id": "ber", "country_id": "de", "name": stacked, "servers_available": 2,
        ]))
        #expect(stackedCity.name == "Node ")
    }

    @Test
    func verifyDeviceResponse() throws {
        let response = try decode(VerifyDeviceResponse.self, #"{"id":"dev-1","is_enrolled":true,"is_banned":false}"#)
        #expect(response.id == "dev-1")
        #expect(response.isEnrolled)
        #expect(!response.isBanned)
    }

    @Test
    func versionResponseInsideTheDataEnvelope() throws {
        let envelope = try decode(
            DataResponse<[VersionResponse]>.self,
            #"{"data":[{"key":"minimal_ios_version","value":"2.4.0"},{"key":"minimal_macos_version","value":"2.4.0"}]}"#
        )
        #expect(envelope.data.map(\.key) == ["minimal_ios_version", "minimal_macos_version"])
        #expect(envelope.data.first?.value == "2.4.0")
    }

    @Test
    func ipResponse() throws {
        let response = try decode(
            IPResponse.self,
            #"{"ip":"203.0.113.7","information":{"city":"Berlin","country":"Germany","country_code":"DE","latitude":52.5,"longitude":13.4}}"#
        )
        #expect(response == IPResponse(
            ip: "203.0.113.7",
            information: IPLocation(city: "Berlin", country: "Germany", countryCode: "DE", latitude: 52.5, longitude: 13.4)
        ))
    }

    @Test
    func mirrorListEntry() throws {
        let mirror = try decode(Mirror.self, #"{"type":"SNI_SPOOF","endpoint":"203.0.113.9","available_sni_options":["cdn.example"]}"#)
        #expect(mirror.type == .sniSpoof)
        #expect(mirror.endpoint == "203.0.113.9")
        #expect(mirror.availableSniOptions == ["cdn.example"])
    }

    @Test
    func storableToken() throws {
        let token = try decode(DeviceToken.self, #"{"id":"tok-1","token":"secret"}"#)
        #expect(token.id == "tok-1")
        #expect(token.token == "secret")
    }
}
