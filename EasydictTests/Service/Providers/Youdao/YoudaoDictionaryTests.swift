//
//  YoudaoDictionaryTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("Youdao dictionary entries", .tags(.unit))
struct YoudaoDictionaryTests {
    @Test("Collins and bilingual examples survive decoding independently of display settings and reset together")
    func optionalSections() throws {
        let json = """
        {
          "collins":{"collins_entries":[{"entries":{"entry":[{"tran_entry":[
            {"tran":"The number 5. 五","registr":{}},{"tran":"A decline. 下降"},{"tran":"Three."},{"tran":"Four."}
          ]}]}}]},
          "blng_sents_part":{"sentence-pair":[{"sentence-eng":"Count to <b>five</b>.","sentence-translation":"数到五。"}]}
        }
        """
        let result = QueryResult()
        result.update(dictV4: try JSONDecoder().decode(YoudaoDictResponseV4.self, from: Data(json.utf8)))
        let sections = try #require(result.youdaoSections)
        #expect(sections.collinsSenses?.map(\.definition) == ["The number 5.", "A decline.", "Three."])
        #expect(sections.collinsSenses?.first?.meaning == "五")
        #expect(sections.exampleSentences?.first?.translation == "数到五。")
        result.reset()
        #expect(result.youdaoSections == nil)
    }

    @Test("Missing phonetics preserve the word in the US speech URL, including form delimiters")
    func fallbackVoice() throws {
        let json = #"{"ec":{"word":{"trs":[{"pos":"noun","tran":"语言"}]}}}"#
        let result = QueryResult()
        result.queryText = "C++ & x=y"
        result.update(dictV4: try JSONDecoder().decode(YoudaoDictResponseV4.self, from: Data(json.utf8)))

        let entry = try #require(result.dictionaryEntry)
        let url = try #require(entry.phonetics?.first?.speakURL)
        #expect(url == result.fromSpeakURL && url == result.queryModel.audioURL)
        #expect(url.contains("%2B%2B"))
        let items = try #require(URLComponents(string: url)?.queryItems)
        #expect(items.first { $0.name == "audio" }?.value == result.queryText)
        #expect(items.first { $0.name == "type" }?.value == "2")
        #expect(entry.parts?.first?.part == "n.")
    }

    @Test("Chinese entries precede web meanings and keep missing and empty lists distinct")
    func chineseAndWebEntries() throws {
        let json = """
        {
          "ce":{"word":{"trs":[{"#text":"good","#tran":"好"},{"#text":"fine"},{}]}},
          "web_trans":{"web-translation":[{"key":"well"}]}
        }
        """
        let result = QueryResult()
        result.update(dictV4: try JSONDecoder().decode(YoudaoDictResponseV4.self, from: Data(json.utf8)))
        let phrases = try #require(result.dictionaryEntry?.simpleWords)
        #expect(phrases.map(\.word) == ["good", "fine", "well"])
        #expect(phrases.map(\.means) == [["好"], [], nil])
    }

    @Test(
        "Empty or whitespace-only Chinese dictionary entries do not create a synthetic dictionary result",
        arguments: [
            ##"{"ce":{"word":{"trs":[{}]}}}"##,
            ##"{"ce":{"word":{"trs":[{"#tran":""}]}}}"##,
            ##"{"ce":{"word":{"trs":[{"#text":"  ","#tran":" "}]}}}"##,
        ]
    )
    func emptyChineseEntriesDoNotCreateResult(_ json: String) throws {
        let result = QueryResult()
        result.update(dictV4: try JSONDecoder().decode(YoudaoDictResponseV4.self, from: Data(json.utf8)))
        #expect(result.dictionaryEntry == nil)
        #expect(!result.hasTranslatedResult)
    }
}
