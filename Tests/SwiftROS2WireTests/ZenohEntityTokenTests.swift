// ZenohEntityTokenTests.swift
// Reading rmw_zenoh liveliness tokens of every kind. What the publisher tokens hold is
// covered by ZenohPublisherTokenTests, through the same parser.

import XCTest

@testable import SwiftROS2Wire

final class ZenohEntityTokenTests: XCTestCase {
    private let messageHash = "RIHS01_" + String(repeating: "ab", count: 32)

    /// Whatever ``ZenohWireCodec/makeEntityLivelinessToken`` writes reads back, for every
    /// kind of endpoint on every distribution, with and without a hash.
    func testEveryKindOfEndpointRoundTrips() throws {
        for distro in ROS2Distro.allCases {
            let codec = ZenohWireCodec(distro: distro)
            for kind in ZenohEntityToken.Kind.allCases where kind != .node {
                for hash in [nil, messageHash] {
                    let token = codec.makeEntityLivelinessToken(
                        entityKind: kind.rawValue, domainId: 42, sessionId: "0123abcd", nodeId: "3", entityId: "17",
                        nodeNamespace: "/gt", nodeName: "node", name: "/gt/reset",
                        ddsTypeName: "std_srvs::srv::dds_::Trigger_", typeHash: hash, qos: .latched)
                    XCTAssertEqual(
                        ZenohWireCodec.parseEntityToken(token),
                        ZenohEntityToken(
                            kind: kind, nodeName: "node", nodeNamespace: "/gt",
                            endpoint: ZenohEntityToken.Endpoint(
                                name: "/gt/reset", typeName: "std_srvs/srv/Trigger",
                                typeHash: distro == .humble ? nil : hash, reliability: .reliable,
                                durability: .transientLocal)),
                        token)
                }
            }
        }
    }

    /// A subscription asks, a publisher offers: a reliability that is neither RELIABLE nor
    /// BEST_EFFORT must not make a subscription look less demanding, nor a publisher better.
    func testAnUnknownReliabilityIsReliableOfASubscriptionOnly() throws {
        for (field, subscription, publisher) in [
            ("", QoSPolicy.Reliability.reliable, QoSPolicy.Reliability.reliable), ("1", .reliable, .reliable),
            ("2", .bestEffort, .bestEffort), ("0", .reliable, .bestEffort), ("4", .reliable, .bestEffort),
            ("x", .reliable, .bestEffort),
        ] {
            func reliability(_ kind: String) throws -> QoSPolicy.Reliability {
                let token =
                    "@ros2_lv/0/z/1/2/\(kind)/%/%/n/%t/std_msgs::msg::dds_::String_/\(messageHash)/"
                    + "\(field)::,10:,:,:,,"
                return try XCTUnwrap(ZenohWireCodec.parseEntityToken(token)?.endpoint, token).reliability
            }
            XCTAssertEqual(try reliability("MS"), subscription, "MS '\(field)'")
            XCTAssertEqual(try reliability("MP"), publisher, "MP '\(field)'")
        }
    }

    func testANodeTokenRoundTripsWithoutAnEndpoint() {
        for (namespace, expected) in [("", "/"), ("/", "/"), ("/a/b", "/a/b")] {
            let token = ZenohWireCodec(distro: .jazzy).makeNodeLivelinessToken(
                domainId: 0, sessionId: "0123abcd", nodeId: "3", nodeNamespace: namespace, nodeName: "node")
            XCTAssertEqual(
                ZenohWireCodec.parseEntityToken(token),
                ZenohEntityToken(kind: .node, nodeName: "node", nodeNamespace: expected, endpoint: nil), token)
        }
    }

    /// An endpoint needs its topic or service; a kind of a later rmw_zenoh is not guessed at.
    func testTokensThatCannotBeRead() {
        let rejected = [
            "",
            "@ros2_lv/0/z/1/1/NN/%/%",
            "@ros2_lv/0/z/1/1/NN/%/%/",
            "@ros2_xx/0/z/1/1/NN/%/%/n",
            "@ros2_lv/0/z/1/2/AS/%/%/n/%t/tf2_msgs::action::dds_::LookupTransform_/\(messageHash)/::,10:,:,:,,",
            "@ros2_lv/0/z/1/2/MS/%/%/n",
            "@ros2_lv/0/z/1/2/MS/%/%/n/%t/std_msgs::msg::dds_::String_/\(messageHash)",
            "@ros2_lv/0/z/1/2/SS/%/%/n/%s/std_srvs::srv::dds_::Trigger_",
            "@ros2_lv/0/z/1/2/SS/%/%/n/%/std_srvs::srv::dds_::Trigger_/\(messageHash)/::,10:,:,:,,",
            "@ros2_lv/0/z/1/2/SC/%/%/n/%s//\(messageHash)/::,10:,:,:,,",
            "@ros2_lv/0/z/1/2/SC/%/%/n/%s/std_srvs::srv::dds_::Trigger_/\(messageHash)/garbage",
        ]
        for token in rejected {
            XCTAssertNil(ZenohWireCodec.parseEntityToken(token), token)
        }
    }
}
