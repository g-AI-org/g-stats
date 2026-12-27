//
//  Repeater.swift
//  Kit
//
//  Created by Serhiy Mytrovtsiy on 27/06/2022.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2022 Serhiy Mytrovtsiy. All rights reserved.
//

import Foundation

/// A periodic task on the shared `TickClock`, so every reader wakes on the same second boundary.
internal class Repeater {
    private let subscription: TickClock.Subscription

    internal init(seconds: Int, callback: @escaping (() -> Void)) {
        self.subscription = TickClock.shared.subscribe(interval: seconds, label: "eu.exelban.Stats.Repeater", handler: callback)
    }

    deinit {
        self.subscription.pause()
    }

    internal func start() {
        self.subscription.start()
    }

    internal func pause() {
        self.subscription.pause()
    }

    internal func fireNow() {
        self.subscription.fireNow()
    }

    internal func reset(seconds: Int, restart: Bool = false) {
        self.subscription.pause()
        self.subscription.setInterval(seconds)

        if restart {
            // The restart read runs on the task's own queue, not on the caller's (often the main)
            // thread, so it neither blocks the UI nor overlaps a read that is still running.
            self.start()
            self.fireNow()
        }
    }
}
