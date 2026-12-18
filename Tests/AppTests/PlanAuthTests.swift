import Providers
import XCTest

@testable import SkySteerApp

final class PlanAuthTests: XCTestCase {
    func testBrowserCallback() throws {
        let url = "/auth/callback?state=expected&client_id=issued&code=a%2Bb"
        let (code, client) = try PlanAuth.callback(url, state: "expected", client: nil)
        XCTAssertEqual(code, "a+b")
        XCTAssertEqual(client, "issued")
        XCTAssertThrowsError(try PlanAuth.callback(url, state: "wrong", client: nil))
        XCTAssertThrowsError(try PlanAuth.callback(url, state: "expected", client: "other"))
        XCTAssertThrowsError(try PlanAuth.callback(url + "&state=expected", state: "expected", client: nil))
        XCTAssertThrowsError(
            try PlanAuth.callback("/auth/callback?state=expected&error=access_denied", state: "expected", client: nil))
        XCTAssertEqual(PlanAuth.form(["code": "a+b =/"]), "code=a%2Bb%20%3D%2F")
    }

    func testNoAccidentalBilling() {
        var draft = ProviderDraft()
        draft.key = "typed"
        draft.plan = true
        let env = [ProviderDraft.environmentName: "environment"]
        XCTAssertNil(draft.resolvedKey(environment: env))
        draft.connected = true
        XCTAssertEqual(draft.resolvedKey(environment: env), PlanAccess.reference)
        draft.plan = false
        XCTAssertEqual(draft.resolvedKey(environment: env), "typed")
    }
}
