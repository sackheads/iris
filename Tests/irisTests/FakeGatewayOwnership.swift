import Foundation
@testable import IrisKit

/// The gateway's ownership rule (C4) in the fake gateways (#1664): a task id is `{principal}--{nuid}`, and a send under
/// one whose prefix isn't the token's principal gets the gateway's own 403. Every fake's token belongs to `iris-dev`,
/// the principal the test clients sign as, so a client that mints another prefix fails here rather than live.
enum FakeGatewayOwnership {
    static let tokenPrincipal = "iris-dev"

    static func refusal(taskId: String?, url: URL, tokenPrincipal: String = tokenPrincipal) -> (HTTPURLResponse, Data)? {
        guard taskId?.hasPrefix(tokenPrincipal + "--") != true else { return nil }
        let body = #"{"error":"taskId does not belong to principal \#(tokenPrincipal)"}"#
        return (HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
    }
}
