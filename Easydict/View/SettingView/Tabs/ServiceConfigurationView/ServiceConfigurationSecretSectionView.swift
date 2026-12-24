//
//  ServiceConfigurationSecretSectionView.swift
//  Easydict
//
//  Created by phlpsong on 2024/1/31.
//  Copyright © 2024 izual. All rights reserved.
//

import Combine
import Defaults
import SwiftUI

// MARK: - ServiceConfigurationSecretSectionView

struct ServiceConfigurationSecretSectionView<Content: View>: View {
    // MARK: Lifecycle

    init(
        service: QueryService,
        observeKeys: [Defaults.Key<String>],
        requiredKeys: [Defaults.Key<String>]? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.service = service
        self.content = content()
        self.viewModel = ServiceValidationViewModel(
            observing: observeKeys,
            requiredKeys: requiredKeys ?? observeKeys
        )
    }

    // MARK: Internal

    var service: QueryService
    let content: Content

    var header: some View {
        HStack(alignment: .lastTextBaseline) {
            if service is CLIService {
                Text("service.cli.translation_settings")
            } else if service is CustomOpenAIService {
                CustomServiceName(uuid: service.uuid) { name in
                    Text(verbatim: name)
                }
            } else {
                Text(service.name())
            }
            Spacer()
        }
    }

    var footer: some View {
        HStack {
            Spacer()

            Button {
                validate()
            } label: {
                Group {
                    if viewModel.isValidating {
                        ProgressView()
                            .controlSize(.small)
                            .progressViewStyle(.circular)
                    } else {
                        Text("service.configuration.validate")
                    }
                }
            }
            .disabled(viewModel.isValidateBtnDisabled || viewModel.isValidating)
        }
    }

    var body: some View {
        Section {
            content
        } header: {
            header
        } footer: {
            if !(service is CLIService) { footer }
        }
        .alert(viewModel.alertTitle, isPresented: $viewModel.isAlertPresented) {
            Button("ok") {
                viewModel.reset()
            }
        } message: {
            Text(viewModel.errorMessage.prefix(1000))
        }
        .onReceive(servicePaneDidHide) {
            cancelValidation()
        }
        .onDisappear {
            cancelValidation()
            viewModel.invalidate()
        }
    }

    func validate() {
        guard !viewModel.isValidating else { return }
        viewModel.isValidating = true

        validationTask = Task {
            do {
                let result = await service.validate()
                guard !Task.isCancelled else { return }
                if let error = result.error {
                    throw error
                }

                viewModel.alertTitle = "service.configuration.validation_success"
                viewModel.errorMessage = result.validationMessage ?? result.errorMessage ?? ""

            } catch {
                viewModel.alertTitle = "service.configuration.validation_fail"
                viewModel.errorMessage = error.localizedDescription
            }

            viewModel.isValidating = false
            viewModel.isAlertPresented = true

            let alertTitle = NSLocalizedString(viewModel.alertTitle.stringKey!, comment: "")
            logInfo("\(service.serviceType().rawValue) \(alertTitle)")
        }
    }

    // MARK: Private

    @Environment(\.servicePaneDidHide) private var servicePaneDidHide
    @State private var validationTask: Task<(), Never>?
    @ObservedObject private var viewModel: ServiceValidationViewModel

    private func cancelValidation() {
        guard let validationTask else { return }
        validationTask.cancel()
        self.validationTask = nil
        viewModel.reset()
    }
}

extension LocalizedStringKey {
    var stringKey: String? {
        Mirror(reflecting: self).children.first(where: { $0.label == "key" })?.value as? String
    }
}

// MARK: - ServiceValidationViewModel

@MainActor
private class ServiceValidationViewModel: ObservableObject {
    // MARK: Lifecycle

    /// Observed fields can be optional; only required fields prevent validation when empty.
    init(
        observing keys: [Defaults.Key<String>],
        requiredKeys: [Defaults.Key<String>]
    ) {
        self.isValidateBtnDisabled = requiredKeys.contains(where: { Defaults[$0].isEmpty })

        // Include required fields even if the caller does not explicitly observe them.
        self.validationSubscription = Defaults.publisher(keys: Array(Set(keys + requiredKeys)))
            .throttle(for: 0.5, scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let hasEmptyInput = requiredKeys.contains(where: { Defaults[$0].isEmpty })
                guard isValidateBtnDisabled != hasEmptyInput else { return }
                self.isValidateBtnDisabled = hasEmptyInput
            }
    }

    // MARK: Internal

    @Published var isAlertPresented = false
    @Published var isValidating = false
    @Published var alertTitle = LocalizedStringKey(String())
    @Published var errorMessage = ""
    @Published var isValidateBtnDisabled = false

    func invalidate() {
        validationSubscription = nil
    }

    func reset() {
        isValidating = false
        alertTitle = LocalizedStringKey(String())
        errorMessage = ""
        isAlertPresented = false
    }

    // MARK: Private

    private var validationSubscription: AnyCancellable?
}

#Preview {
    ServiceConfigurationSecretSectionView(service: BingService(), observeKeys: [.bingCookieKey], requiredKeys: []) {
        SecureInputCell(
            textFieldTitleKey: "service.configuration.bing.cookie.title",
            key: .bingCookieKey
        )
    }
}
