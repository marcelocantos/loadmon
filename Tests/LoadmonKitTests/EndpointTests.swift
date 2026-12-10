// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing

@Test func aPeerRowDecodesAndAnswersToItsNames() {
    let object: [String: Any] = ["peers": [
        ["id": "monkey-man", "name": "Monkey Man", "ssh": "marcelo@monkey-man.local", "local_port": 40001,
         "remote_port": 18746, "state": "up"],
        ["id": "broken", "name": "Broken"],
    ]]
    let peers = PeerInfo.decode(object)
    #expect(peers.count == 1)
    let peer = peers[0]
    #expect(peer.endpoint.base == "http://127.0.0.1:40001")
    #expect(peer.endpoint.hostHeader == "127.0.0.1:18746")
    for name in ["monkey-man", "Monkey Man", "monkey-man.local", "MONKEY-MAN", "marcelo@monkey-man.local"] {
        #expect(peer.matches(name), "\(name)")
    }
    #expect(!peer.matches("monkey"))
    #expect(DaemonEndpoint.local.base == "http://127.0.0.1:\(LoadmonAPI.defaultPort)")
}

/// A peer's API accepts only its own loopback Host header. Through a forward on another port the
/// client must still send that header, and URLSession must not replace it with the URL's.
@Test func theClientSendsTheFarSideHostHeader() throws {
    let server = LoadmonServer(handler: { _, _ in LoadmonAPI.jsonOK(["peers": []]) })
    let port = try server.start(host: "127.0.0.1", port: 0)
    defer { server.stop() }
    // As if the forward listened on `port` and the far daemon on `port` too: accepted.
    #expect(DaemonClient.get("/v1/peers", from: DaemonEndpoint(localPort: port, remotePort: port)) != nil)
    // A header naming another port is what the far daemon refuses; this proves the header is sent.
    let other: UInt16 = port == 18746 ? 18747 : 18746
    #expect(DaemonClient.get("/v1/peers", from: DaemonEndpoint(localPort: port, remotePort: other)) == nil)
}
