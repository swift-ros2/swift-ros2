import Foundation
import SwiftROS2
import XCTest

#if !os(Windows)  // the script needs bash
    /// The ROS 2 nodes that `Scripts/host-graph/check.sh` started.
    struct Host {
        let environment = ProcessInfo.processInfo.environment
        let transport: TransportConfig
        let distro: ROS2Distro

        /// What a host calls the node of a DDS endpoint that it knows no node of.
        static let unnamedNode = "_CREATED_BY_BARE_DDS_APP_/_CREATED_BY_BARE_DDS_APP_"

        /// Whether the host knows the nodes of CycloneDDS participants. From Kilted on,
        /// rmw_fastrtps_cpp does not, those of rmw_cyclonedds_cpp among them.
        var namesCycloneDDSNodes: Bool {
            guard environment["ROS2_HOST_RMW"] == "rmw_fastrtps_cpp" else { return true }
            return distro == .humble || distro == .jazzy
        }

        init() throws {
            guard let domainId = environment["ROS2_HOST_DOMAIN_ID"].flatMap(Int.init) else {
                throw XCTSkip("Run through Scripts/host-graph/check.sh, which starts ROS 2 nodes")
            }
            let locator = environment["ROS2_HOST_LOCATOR"] ?? ""
            // The nodes on another machine, where multicast does not reach them: its
            // addresses, separated by commas, as the peers of a DDS session.
            let peers = (environment["ROS2_HOST_DDS_PEERS"] ?? "").split(separator: ",").map {
                DDSPeer.peer(address: String($0), domainId: domainId)
            }
            if !locator.isEmpty {
                transport = .zenoh(locator: locator, domainId: domainId)
            } else if !peers.isEmpty {
                transport = .ddsUnicast(peers: peers, domainId: domainId)
            } else {
                transport = .ddsMulticast(domainId: domainId)
            }
            distro = try XCTUnwrap(environment["ROS2_HOST_DISTRO"].flatMap(ROS2Distro.init))
        }

        func makeContext() async throws -> ROS2Context {
            try await ROS2Context(transport: transport, distro: distro)
        }
    }
#endif
