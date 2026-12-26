//
//  AcknowledgementsView.swift
//  Easydict
//
//  Created by tisfeng on 2024/11/5.
//  Copyright © 2024 izual. All rights reserved.
//

import AcknowList
import SwiftUI

// MARK: - AcknowledgementsView

struct AcknowledgementsView: View {
    // MARK: Lifecycle

    init() {
        loadPackageInfo()
    }

    // MARK: Internal

    var body: some View {
        NavigationStack {
            AcknowListSwiftUIView(acknowList: acknowList)
                .listStyle(.sidebar)
        }
        .thickMaterialWindowBackground()
    }

    // MARK: Private

    @State private var acknowList: AcknowList?

    private mutating func loadPackageInfo() {
        var acknowList = AcknowParser.defaultAcknowList()

        // Manual acknow list
        let manualAcknowList: [Acknow] = [
            .init(
                title: "DictionaryKit",
                repository: URL(string: "https://github.com/NSHipster/DictionaryKit.git")!
            ),
        ]

        acknowList?.acknowledgements += manualAcknowList

        // Update state
        _acknowList = State(initialValue: acknowList)
    }
}

// MARK: - AcknowledgementsView_Previews

struct AcknowledgementsView_Previews: PreviewProvider {
    static var previews: some View {
        AcknowledgementsView()
    }
}
