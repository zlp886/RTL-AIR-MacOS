//
//  AircraftDirectory.swift
//  zlpRTL
//
//  从 adsbdb（https://api.adsbdb.com，免费、不用注册）查飞机和航线的资料。
//  用户点了某架飞机时查；打开了 PicoCalc 连接时，收到的每架飞机都会自动查（见 PicoCalcService）。
//  查过的在内存里记着，不重复请求。发出去的只有飞机的 ICAO 地址和航班号。
//

import Foundation
import Observation

/// 一架飞机的登记资料。字段都可能缺。
nonisolated struct AircraftRecord: Decodable, Sendable {
    var type: String?
    var icaoType: String?
    var manufacturer: String?
    var registration: String?
    var owner: String?
    var ownerCountry: String?
    var photoURL: String?
    var thumbnailURL: String?

    enum CodingKeys: String, CodingKey {
        case type
        case icaoType = "icao_type"
        case manufacturer
        case registration
        case owner = "registered_owner"
        case ownerCountry = "registered_owner_country_name"
        case photoURL = "url_photo"
        case thumbnailURL = "url_photo_thumbnail"
    }
}

nonisolated struct RouteAirport: Decodable, Sendable {
    var name: String?
    var municipality: String?
    var countryName: String?
    var iataCode: String?
    var icaoCode: String?

    enum CodingKeys: String, CodingKey {
        case name
        case municipality
        case countryName = "country_name"
        case iataCode = "iata_code"
        case icaoCode = "icao_code"
    }
}

nonisolated struct Airline: Decodable, Sendable {
    var name: String?
    var icao: String?
    var iata: String?
    var country: String?
}

/// 按航班号查到的航线。
nonisolated struct FlightRoute: Decodable, Sendable {
    var callsignIATA: String?
    var airline: Airline?
    var origin: RouteAirport?
    var destination: RouteAirport?

    enum CodingKeys: String, CodingKey {
        case callsignIATA = "callsign_iata"
        case airline
        case origin
        case destination
    }
}

/// 一次查询的状态。
nonisolated enum Lookup<Value: Sendable>: Sendable {
    case loading
    case found(Value)
    /// 数据库里没有
    case missing
    case failed(String)
}

// 接口返回的外层包装：{"response": {"aircraft": {...}}} 或 {"response": {"flightroute": {...}}}
nonisolated private struct Envelope<Payload: Decodable & Sendable>: Decodable, Sendable {
    var response: Payload
}

nonisolated private struct AircraftPayload: Decodable, Sendable {
    var aircraft: AircraftRecord?
}

nonisolated private struct RoutePayload: Decodable, Sendable {
    var flightroute: FlightRoute?
}

@Observable
final class AircraftDirectory {
    /// 按 ICAO 地址记的飞机资料
    private(set) var records: [UInt32: Lookup<AircraftRecord>] = [:]
    /// 按航班号记的航线
    private(set) var routes: [String: Lookup<FlightRoute>] = [:]

    /// 查一架飞机的资料；有航班号时顺便查航线。已经查到或正在查的不会重复请求，失败过的会重试。
    func load(icao: UInt32, callsign: String?) async {
        if AircraftDirectory.needsLoad(records[icao]) {
            records[icao] = .loading
            do {
                let payload = try await AircraftDirectory.fetch(
                    "aircraft/" + String(format: "%06X", icao), as: AircraftPayload.self)
                if let record = payload?.aircraft {
                    records[icao] = .found(record)
                } else {
                    records[icao] = .missing
                }
            } catch {
                // 中途换了一架飞机导致请求被取消时不算失败，下次再查
                if Task.isCancelled {
                    records[icao] = nil
                } else {
                    records[icao] = .failed(error.localizedDescription)
                }
            }
        }

        guard let callsign, !callsign.isEmpty, AircraftDirectory.needsLoad(routes[callsign]) else { return }
        routes[callsign] = .loading
        do {
            let payload = try await AircraftDirectory.fetch("callsign/" + callsign, as: RoutePayload.self)
            if let route = payload?.flightroute {
                routes[callsign] = .found(route)
            } else {
                routes[callsign] = .missing
            }
        } catch {
            if Task.isCancelled {
                routes[callsign] = nil
            } else {
                routes[callsign] = .failed(error.localizedDescription)
            }
        }
    }

    /// 这架飞机的资料或航线是否还需要查（没查过，或上次失败了）。
    func needsLoad(icao: UInt32, callsign: String?) -> Bool {
        if AircraftDirectory.needsLoad(records[icao]) {
            return true
        }
        guard let callsign, !callsign.isEmpty else { return false }
        return AircraftDirectory.needsLoad(routes[callsign])
    }

    private static func needsLoad<Value>(_ state: Lookup<Value>?) -> Bool {
        switch state {
        case nil, .failed: return true
        case .loading, .found, .missing: return false
        }
    }

    /// - Returns: 数据库里没有时返回 nil
    nonisolated private static func fetch<Payload: Decodable & Sendable>(
        _ path: String, as type: Payload.Type
    ) async throws -> Payload? {
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.adsbdb.com/v0/" + encoded) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        // 用一个通用的客户端名字，不带上本机和工程的信息
        request.setValue("adsb-viewer", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        // 查不到时返回 404，正文是 {"response": "unknown aircraft"}
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Envelope<Payload>.self, from: data).response
    }
}
