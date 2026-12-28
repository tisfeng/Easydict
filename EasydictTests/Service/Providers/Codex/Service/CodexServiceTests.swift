//
//  CodexServiceTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/11/12.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("CodexService", .serialized)
struct CodexServiceTests {
    @Test("parseModelList strips retired minimal effort and captures capabilities")
    func parseModelList() {
        let pages: [[String: Any]] = [
            [
                "data": [
                    [
                        "model": "gpt-6.2-sol",
                        "displayName": "GPT-6.2-Sol",
                        "isDefault": true,
                        "serviceTiers": [["id": "priority"]],
                        "inputModalities": ["text", "image"],
                        "supportedReasoningEfforts": [
                            ["reasoningEffort": "minimal"],
                            ["reasoningEffort": "low"],
                            ["reasoningEffort": "high"],
                        ],
                    ],
                    [
                        "model": "text-only-codex",
                        "inputModalities": ["text"],
                        "supportedReasoningEfforts": [
                            ["reasoningEffort": "default"],
                        ],
                    ],
                    [
                        "model": "hidden-model",
                        "hidden": true,
                    ],
                ],
            ],
        ]

        let models = CodexAppServer.parseModelList(from: pages)
        #expect(models.count == 2)
        #expect(models[0].id == "gpt-6.2-sol")
        #expect(models[0].isDefault)
        #expect(models[0].supportsFastMode == true)
        #expect(models[1].supportsFastMode == false)
        #expect(models[0].supportsImages)
        #expect(models[0].supportedReasoningEfforts == ["low", "high"])
        #expect(models[1].id == "text-only-codex")
        #expect(!models[1].supportsImages)
        #expect(models[1].supportedReasoningEfforts.isEmpty)
    }

    @Test("CodexMCPIsolation extracts server headers, disabling flags, and sandbox validation")
    func mcpIsolation() throws {
        let isolation = CodexMCPIsolation()
        let toml = """
        [mcp_servers.alpha]
        command = "alpha"

        [mcp_servers."beta-server".env]
        KEY = "VALUE"
        """
        let names = isolation.configuredServerNames(in: toml)
        #expect(names == ["alpha", "beta-server"])
        #expect(try isolation.disablingArguments(for: names) == [
            "-c",
            #"mcp_servers={"alpha"={enabled=false},"beta-server"={enabled=false}}"#,
        ])

        let validThread: [String: Any] = [
            "thread": ["id": "thr-1", "ephemeral": true],
            "sandbox": ["type": "readOnly", "networkAccess": false],
            "approvalPolicy": "never",
        ]
        #expect(isolation.acceptsThread(validThread))
        let networkedThread: [String: Any] = [
            "thread": ["id": "thr-1", "ephemeral": true],
            "sandbox": ["type": "readOnly", "networkAccess": true],
            "approvalPolicy": "never",
        ]
        #expect(!isolation.acceptsThread(networkedThread))
    }
}
