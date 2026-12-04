//
//  AuthModel.swift
//  MusicAuthorization の要求と、Apple Music サブスクの状態表示。
//

import Foundation
import Observation
import MusicKit

@MainActor
@Observable
final class AuthModel {
    var status: MusicAuthorization.Status = MusicAuthorization.currentStatus
    /// nil = 未取得
    var canPlayCatalogContent: Bool?
    var canBecomeSubscriber: Bool?
    var subscriptionError: String?

    @ObservationIgnored private let logger: SpikeLogger
    @ObservationIgnored private var updatesTask: Task<Void, Never>?

    init(logger: SpikeLogger) {
        self.logger = logger
    }

    func start() async {
        if status == .notDetermined {
            await request()
        } else {
            logger.log("auth", "status = \(describe(status))")
        }
        await refreshSubscription()
        if updatesTask == nil {
            updatesTask = Task { [weak self] in
                for await sub in MusicSubscription.subscriptionUpdates {
                    self?.apply(sub)
                }
            }
        }
    }

    func request() async {
        let result = await MusicAuthorization.request()
        status = result
        logger.log("auth", "request -> \(describe(result))")
        await refreshSubscription()
    }

    func refreshSubscription() async {
        do {
            let sub = try await MusicSubscription.current
            apply(sub)
        } catch {
            subscriptionError = "\(error)"
            logger.log("error", "MusicSubscription.current failed: \(error)")
        }
    }

    private func apply(_ sub: MusicSubscription) {
        canPlayCatalogContent = sub.canPlayCatalogContent
        canBecomeSubscriber = sub.canBecomeSubscriber
        subscriptionError = nil
        logger.log("auth", "subscription canPlayCatalogContent=\(sub.canPlayCatalogContent) canBecomeSubscriber=\(sub.canBecomeSubscriber)")
    }

    func describe(_ s: MusicAuthorization.Status) -> String {
        switch s {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .authorized: return "authorized"
        @unknown default: return "unknown"
        }
    }
}
