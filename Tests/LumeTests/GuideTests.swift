import Foundation
import XCTest
@testable import illume
@testable import LumeKit

final class GuideTests: XCTestCase {
    func testStartsWithTheSkillAndTheTopics() throws {
        let page = try Guide.page(nil)
        XCTAssertTrue(page.hasPrefix("# Edit video with Illume"), "The skill's header is for agents, not readers")
        for topic in ["- Clips", "- Audio and ducking", "- MCP tools"] { XCTAssertTrue(page.contains(topic), topic) }
        XCTAssertTrue(try Guide.page("skill").hasPrefix("---\nname: illume\n"))
    }

    func testFindsTopics() throws {
        XCTAssertTrue(try Guide.page("clips").hasPrefix("## Clips\n"))
        XCTAssertTrue(try Guide.page("layer fields").hasPrefix("### Layer fields\n"))
        XCTAssertTrue(try Guide.page("ZOOM").hasPrefix("## Zoom to an area\n"))
        XCTAssertFalse(try Guide.page("clips").contains("## Zoom to an area"))
        XCTAssertThrowsError(try Guide.page("sourceStart")) {
            XCTAssertTrue(String(describing: $0).contains("- Titles and other layers"))
        }
        XCTAssertThrowsError(try Guide.page("nonsense")) { XCTAssertTrue(String(describing: $0).contains("- Clips")) }
    }

    func testEveryLinkIsATopic() throws {
        let text = try Guide.page("all")
        let links = text.components(separatedBy: "](").dropFirst().map { $0.components(separatedBy: ")")[0] }
            .filter { $0.hasPrefix("#") || $0.hasPrefix("review.md#") || $0.hasPrefix("recipes.md#") }
            .map { $0.components(separatedBy: "#")[1] }
        XCTAssertGreaterThan(links.count, 5)
        for link in links { XCTAssertNoThrow(try Guide.page(link), link) }
    }

    /// The guide teaches by example, so its recipes must not use fields that Illume refuses.
    func testExamplesAreValid() throws {
        var recipes = 0
        for page in [Guide.skill, try Guide.page("all")] {
            for block in page.components(separatedBy: "```json\n").dropFirst() {
                let json = block.components(separatedBy: "```")[0]
                if json.contains(#""clips""#) {
                    let recipe: Recipe = try decodeChecked(Data(json.utf8), from: "guide")
                    try recipe.check()
                    recipes += 1
                } else {
                    let styles = try JSONDecoder().decode([String: Look].self, from: Data(json.utf8))
                    XCTAssertFalse(styles.isEmpty)
                }
            }
        }
        XCTAssertGreaterThan(recipes, 4)
    }
}
