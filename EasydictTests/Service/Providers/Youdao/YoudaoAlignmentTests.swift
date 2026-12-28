//
//  YoudaoAlignmentTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/21.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("Youdao sentence alignment", .tags(.unit))
struct YoudaoAlignmentTests {
    @Test("Adjacent fragments can share a space, while blank lines must survive")
    func paragraphBoundaries() throws {
        let json = #"""
        {"code":0,"type":"en2zh-CHS","translateResult":[
          [{"src":"The rain stopped. ","tgt":"雨停了。"},{"src":" The sun came out.\n","tgt":"太阳出来了。\n"}],
          [{"src":"\n","tgt":"\n"}],
          [{"src":"Dr. Lee arrived at 3 p.m.","tgt":"李博士下午3点到达。"}]
        ]}
        """#
        let response = try JSONDecoder().decode(YoudaoTranslateResponse.self, from: Data(json.utf8))
        let source = "The rain stopped. The sun came out.\n\nDr. Lee arrived at 3 p.m."
        let translation = "雨停了。太阳出来了。\n\n李博士下午3点到达。"
        let expected = "The rain stopped.\n雨停了。\nThe sun came out.\n太阳出来了。\n\nDr. Lee arrived at 3 p.m.\n李博士下午3点到达。"
        #expect(response.interleavedText(source: source, translation: translation) == expected)
        #expect(response.interleavedText(source: source + " More.", translation: translation) == nil)
        #expect(response.interleavedText(source: source, translation: "雨停了。") == nil)
    }

    @Test("A missing target invalidates the entire comparison")
    func incompletePair() throws {
        let json = #"""
        {"code":0,"type":"en2zh-CHS","translateResult":[[
          {"src":"One. ","tgt":"一。"},{"src":"Two. ","tgt":""},{"src":"Three.","tgt":"三。"}
        ]]}
        """#
        let response = try JSONDecoder().decode(YoudaoTranslateResponse.self, from: Data(json.utf8))
        #expect(response.interleavedText(source: "One. Two. Three.", translation: "一。三。") == nil)
    }
}
