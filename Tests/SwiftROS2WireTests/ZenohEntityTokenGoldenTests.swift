// ZenohEntityTokenGoldenTests.swift
// Every liveliness token of two live nodes with an endpoint of each kind, on each
// distribution, read against what rclpy of that installation reported of them.

import Foundation
import XCTest

@testable import SwiftROS2Wire

final class ZenohEntityTokenGoldenTests: XCTestCase {
    func testHumbleTokens() throws {
        // Humble has no `get_type_description` service: one server less per node.
        try checkGolden("humble", servers: 18, hashed: false)
    }

    func testJazzyTokens() throws {
        try checkGolden("jazzy")
    }

    func testKiltedTokens() throws {
        try checkGolden("kilted")
    }

    /// Lyrical and later add `backends:cpu:` to the endpoints of a point cloud.
    func testLyricalTokens() throws {
        try checkGolden("lyrical", bufferEndpoints: 2)
    }

    func testRollingTokens() throws {
        try checkGolden("rolling", bufferEndpoints: 2)
    }

    /// Reads every `token` row of a fixture that `Scripts/graph-tokens/record.sh` wrote and
    /// compares the result with its other rows. The rows are those of `observe.py`; rclpy
    /// tells the hash and the QoS of a topic's endpoints only.
    private func checkGolden(
        _ distro: String, servers: Int = 20, bufferEndpoints: Int = 0, hashed: Bool = true,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let url = try XCTUnwrap(
            Bundle.module.url(
                forResource: "rmw_zenoh_graph_tokens_\(distro)", withExtension: "txt", subdirectory: "Fixtures"),
            file: file, line: line)
        var tokens: [String] = []
        var expected: [String] = []
        for row in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") where !row.hasPrefix("#") {
            if row.hasPrefix("token\t") {
                tokens.append(String(row.dropFirst("token\t".count)))
            } else {
                expected.append(String(row))
            }
        }

        let entities = tokens.compactMap(ZenohWireCodec.parseEntityToken)
        XCTAssertEqual(entities.count, tokens.count, "a token was not read", file: file, line: line)
        XCTAssertEqual(entities.map(row).sorted(), expected.sorted(), file: file, line: line)

        let kinds = Dictionary(grouping: entities, by: \.kind).mapValues(\.count)
        XCTAssertEqual(
            kinds,
            [.node: 2, .publisher: 10, .subscription: 5, .serviceServer: servers, .serviceClient: 4],
            file: file, line: line)
        XCTAssertEqual(
            tokens.filter { $0.hasSuffix("/backends:cpu:") }.count, bufferEndpoints, file: file, line: line)
        // Services carry a hash as topics do, although rclpy does not tell it.
        for endpoint in entities.compactMap(\.endpoint) {
            XCTAssertEqual(
                endpoint.typeHash?.hasPrefix("RIHS01_") ?? false, hashed, endpoint.name, file: file, line: line)
        }
    }

    /// The row `observe.py` prints for an entity.
    private func row(_ entity: ZenohEntityToken) -> String {
        var fields = [entity.nodeName, entity.nodeNamespace]
        if let endpoint = entity.endpoint {
            var described = [endpoint.name, endpoint.typeName]
            if entity.kind == .publisher || entity.kind == .subscription {
                described += [
                    endpoint.typeHash ?? "-",
                    endpoint.reliability == .reliable ? "RELIABLE" : "BEST_EFFORT",
                    endpoint.durability == .transientLocal ? "TRANSIENT_LOCAL" : "VOLATILE",
                ]
            }
            fields = described + fields
        }
        let kinds: [ZenohEntityToken.Kind: String] = [
            .node: "node", .publisher: "pub", .subscription: "sub", .serviceServer: "srv", .serviceClient: "cli",
        ]
        return ([kinds[entity.kind] ?? "?"] + fields).joined(separator: "\t")
    }
}
