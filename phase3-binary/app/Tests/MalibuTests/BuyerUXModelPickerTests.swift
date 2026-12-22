import Foundation
import XCTest
@testable import Malibu

final class BuyerUXModelPickerTests: XCTestCase {
    // MARK: - Connected Apps Model Display & Collision Disambiguation

    func testConnectedModelUsesMainModelDisplayNameAndPickerLabelsDisambiguateCollisions() throws {
        let raw = Data("""
        {
          "object": "list",
          "data": [
            {
              "id": "glm-5.3-flash-uncensored",
              "display_name": "GLM 5.3 Flash Uncensored",
              "max_context_tokens": 131072,
              "capabilities": { "tools": true, "ehbp": true, "vision": false }
            },
            {
              "id": "zai-org/glm-5.3-uncensored",
              "display_name": "Bad\\u0007Name",
              "max_context_tokens": 65536,
              "capabilities": { "tools": true }
            },
            {
              "id": "vendor-a/qwen3-coder-30b",
              "max_context_tokens": 131072,
              "capabilities": { "tools": true }
            },
            {
              "id": "vendor-b/qwen3-coder-30b",
              "max_context_tokens": 131072,
              "capabilities": { "tools": true }
            }
          ]
        }
        """.utf8)
        let models = try ConnectedGatewayClient.decodeModels(raw)
        XCTAssertEqual(models.count, 4)

        let explicit = try XCTUnwrap(models.first { $0.id == "glm-5.3-flash-uncensored" })
        XCTAssertEqual(explicit.displayName, "GLM 5.3 Flash Uncensored")
        XCTAssertEqual(explicit.humanReadableName, "GLM 5.3 Flash Uncensored")

        let controlRejected = try XCTUnwrap(models.first { $0.id == "zai-org/glm-5.3-uncensored" })
        XCTAssertNil(controlRejected.displayName)
        XCTAssertEqual(controlRejected.humanReadableName, "GLM 5.3 Uncensored")

        let labels = ModelDisplayName.pickerLabels(for: models)
        XCTAssertEqual(labels["glm-5.3-flash-uncensored"], "GLM 5.3 Flash Uncensored")
        XCTAssertEqual(labels["vendor-a/qwen3-coder-30b"], "Qwen3 Coder 30B (vendor-a/qwen3-coder-30b)")
        XCTAssertEqual(labels["vendor-b/qwen3-coder-30b"], "Qwen3 Coder 30B (vendor-b/qwen3-coder-30b)")
    }
}
