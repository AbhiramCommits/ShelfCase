import XCTest

/// Uses the app like a person would, against the real API on this computer.
/// `scripts/ui-tests.sh` starts the API, the network proxy and these tests.
final class FlowTests: XCTestCase {
    private let api = Server(base: "http://127.0.0.1:4000")
    private let proxy = Server(base: "http://127.0.0.1:4001")
    private let app = XCUIApplication()
    private var name = ""

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(api.isUp, "Start the API first: scripts/ui-tests.sh")
        network("online")
        name = "Test \(Int(Date().timeIntervalSince1970 * 10) % 10_000_000)"
        app.launchArguments = ["-shelfcase.apiBaseURL", proxy.base, "-shelfcase.apiToken", "dev-alice"]
        app.launch()
    }

    override func tearDown() {
        network("online")
    }

    func testAddItemWithPhotoFromTheLibrary() throws {
        app.buttons["Add"].tap()
        app.buttons["Choose from library"].tap()
        let photo = app.scrollViews.images.firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        photo.tap()
        XCTAssertTrue(app.textFields["Title"].waitForExistence(timeout: 20))
        fill("Title", name)
        fill("Purchase price", "12.50")
        fill("Estimated value", "20")
        screenshot("add-item")
        app.navigationBars.buttons["Save"].tap()

        let item = try waitForItem(name)
        XCTAssertEqual(item["purchasePriceCents"] as? Int, 1250)
        XCTAssertEqual(item["estimatedValueCents"] as? Int, 2000)
        XCTAssertTrue((item["imageLocalPath"] as? String)?.hasSuffix(".jpg") == true, "No photo was stored")
        XCTAssertTrue(card(name).waitForExistence(timeout: 10))
        waitUntilNothingIsQueued()
        screenshot("collection")
    }

    func testOfflineChangesSurviveARestartAndArriveOnce() throws {
        add("\(name) A")
        _ = try waitForItem("\(name) A")
        waitUntilNothingIsQueued()

        network("offline")
        rename("\(name) A", to: "\(name) A2")
        add("\(name) B")
        rename("\(name) B", to: "\(name) B2")
        XCTAssertEqual(items(name).map(\.title), ["\(name) A"])
        screenshot("offline")

        app.terminate()
        app.launch()
        XCTAssertTrue(card("\(name) B2").waitForExistence(timeout: 20))
        XCTAssertTrue(card("\(name) A2").exists)

        network("online")
        try wait("both changes on the server") { items(name).map(\.title) == ["\(name) A2", "\(name) B2"] }
        waitUntilNothingIsQueued()
    }

    func testAnEditAfterALostReplyIsNotUndone() throws {
        network("lose-replies")
        add(name)
        _ = try waitForItem(name)
        rename(name, to: "\(name) edited")

        network("online")
        try wait("the edit on the server") { items(name).map(\.title) == ["\(name) edited"] }
        waitUntilNothingIsQueued()
        XCTAssertTrue(card("\(name) edited").exists)
    }

    func testDeletedItemDisappearsEverywhere() throws {
        add(name)
        _ = try waitForItem(name)
        open(name)
        let delete = app.buttons["Delete item"]
        scroll(to: delete)
        delete.tap()
        app.sheets.buttons["Delete"].firstMatch.tap()
        try wait("the delete on the server") { items(name).isEmpty }
        XCTAssertFalse(card(name).waitForExistence(timeout: 2))
    }

    func testProposedTradeBringsTheOtherItem() throws {
        add("\(name) mine")
        _ = try waitForItem("\(name) mine")
        let wanted = try createItem("\(name) theirs", token: "dev-bob")
        refresh()

        app.tabBars.buttons["Trades"].tap()
        app.buttons["Propose"].firstMatch.tap()
        choose("\(name) mine")
        choose("\(name) theirs")
        screenshot("propose-trade")
        app.navigationBars["Propose a swap"].buttons["Propose"].tap()

        var trade: String?
        try wait("the offer on the server") {
            let trades = api.get("/trades?role=incoming&status=proposed", token: "dev-bob")["trades"] as? [[String: Any]]
            trade = trades?.first { ($0["requestedItemIds"] as? [String]) == [wanted] }?["id"] as? String
            return trade != nil
        }
        XCTAssertEqual(api.send("POST", "/trades/\(try XCTUnwrap(trade))/accept", token: "dev-bob").status, 200)

        app.tabBars.buttons["Collection"].tap()
        refresh()
        XCTAssertTrue(card("\(name) theirs").waitForExistence(timeout: 20))
        XCTAssertFalse(card("\(name) mine").exists)
    }

    func testAcceptingAnOfferSwapsTheItems() throws {
        add("\(name) mine")
        let mine = try XCTUnwrap(try waitForItem("\(name) mine")["id"] as? String)
        let theirs = try createItem("\(name) theirs", token: "dev-carol")
        let me = try XCTUnwrap(api.get("/me", token: "dev-alice")["id"] as? String)
        // Decline the seeded offers first, so there is exactly one to accept.
        for trade in api.get("/trades?role=incoming&status=proposed", token: "dev-alice")["trades"] as? [[String: Any]] ?? [] {
            _ = api.send("POST", "/trades/\(trade["id"] as? String ?? "")/decline", token: "dev-alice")
        }
        let offer = ["receiverUserId": me, "offeredItemIds": [theirs], "requestedItemIds": [mine]] as [String: Any]
        XCTAssertEqual(api.send("POST", "/trades", token: "dev-carol", body: offer).status, 201)

        app.tabBars.buttons["Trades"].tap()
        let accept = app.buttons["Accept"].firstMatch
        XCTAssertTrue(accept.waitForExistence(timeout: 20))
        screenshot("trades")
        accept.tap()
        try wait("the new owner") {
            (api.get("/items/\(theirs)", token: "dev-alice")["item"] as? [String: Any])?["ownerUserId"] as? String == me
        }
        app.tabBars.buttons["Collection"].tap()
        XCTAssertTrue(card("\(name) theirs").waitForExistence(timeout: 20))
    }

    func testItemWithPriceHistoryAndPortfolio() throws {
        let item = try createItem(name, token: "dev-alice")
        for value in [3000, 3400, 3200, 4100] {
            let price = ["sourceLabel": "Shop", "valueCents": value] as [String: Any]
            XCTAssertEqual(api.send("POST", "/items/\(item)/observations", token: "dev-alice", body: price).status, 201)
        }
        refresh()
        open(name)
        XCTAssertTrue(app.staticTexts["Price history"].waitForExistence(timeout: 10))
        screenshot("item")
        app.tabBars.buttons["Portfolio"].tap()
        XCTAssertTrue(app.staticTexts["Estimated value"].waitForExistence(timeout: 10))
        screenshot("portfolio")
    }

    // MARK: - Steps

    private func add(_ title: String) {
        app.buttons["Add"].tap()
        fill("Title", title)
        app.navigationBars.buttons["Save"].tap()
        XCTAssertTrue(card(title).waitForExistence(timeout: 15))
    }

    private func rename(_ title: String, to newTitle: String) {
        open(title)
        let field = app.textFields["Title"]
        scroll(to: field)
        field.press(forDuration: 1.2)
        app.menuItems["Select All"].tap()
        field.typeText(newTitle)
        app.navigationBars.buttons["Save"].tap()
        app.navigationBars.buttons["Collection"].tap()
        XCTAssertTrue(card(newTitle).waitForExistence(timeout: 15))
    }

    private func open(_ title: String) {
        XCTAssertTrue(card(title).waitForExistence(timeout: 20))
        card(title).tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
    }

    private func card(_ title: String) -> XCUIElement {
        app.scrollViews.staticTexts[title].firstMatch
    }

    private func choose(_ title: String) {
        let row = app.staticTexts[title].firstMatch
        scroll(to: row)
        row.tap()
    }

    private func fill(_ field: String, _ text: String) {
        let input = app.textFields[field]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        scroll(to: input)
        input.tap()
        input.typeText(text)
    }

    private func scroll(to element: XCUIElement) {
        for _ in 0..<12 where !(element.exists && element.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(element.exists && element.isHittable, "Not on the screen: \(element)")
    }

    private func refresh() {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
    }

    private func waitUntilNothingIsQueued() {
        let queued = app.staticTexts["queued-changes"]
        let empty = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: queued)
        wait(for: [empty], timeout: 70)
    }

    private func screenshot(_ title: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = title
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - Server

    private func network(_ mode: String) {
        XCTAssertEqual(proxy.send("PUT", "/__mode/\(mode)", token: "").status, 200)
    }

    private func createItem(_ title: String, token: String) throws -> String {
        let answer = api.send("POST", "/items", token: token, body: ["title": title, "estimatedValueCents": 4200])
        XCTAssertEqual(answer.status, 201)
        return try XCTUnwrap((answer.json["item"] as? [String: Any])?["id"] as? String)
    }

    private func items(_ search: String) -> [(title: String, json: [String: Any])] {
        let query = search.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? search
        let rows = api.get("/items?limit=500&search=\(query)", token: "dev-alice")["items"] as? [[String: Any]] ?? []
        return rows.map { ($0["title"] as? String ?? "", $0) }.sorted { $0.0 < $1.0 }
    }

    private func waitForItem(_ title: String) throws -> [String: Any] {
        try wait("\(title) on the server") { items(title).contains { $0.title == title } }
        return items(title).first { $0.title == title }?.json ?? [:]
    }

    private func wait(_ what: String, _ done: () -> Bool) throws {
        let end = Date().addingTimeInterval(75)
        while Date() < end {
            if done() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTFail("Still waiting for \(what). Server has: \(items(name).map(\.title))")
    }
}

private struct Server {
    let base: String

    var isUp: Bool { send("GET", "/health", token: "").status == 200 }

    func get(_ path: String, token: String) -> [String: Any] {
        send("GET", path, token: token).json
    }

    func send(_ method: String, _ path: String, token: String, body: [String: Any]? = nil) -> (status: Int, json: [String: Any]) {
        var request = URLRequest(url: URL(string: base + path)!, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let answered = DispatchSemaphore(value: 0)
        var result: (Int, [String: Any]) = (0, [:])
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            result = ((response as? HTTPURLResponse)?.statusCode ?? 0, json ?? [:])
            answered.signal()
        }.resume()
        answered.wait()
        return result
    }
}
