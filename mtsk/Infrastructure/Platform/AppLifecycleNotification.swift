//
//  AppLifecycleNotification.swift
//  mtsk
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// 应用前后台生命周期通知的平台适配器，使 Application 层无需直接引入 UIKit。
enum AppLifecycleNotification {
    static var didEnterBackground: Notification.Name? {
        #if canImport(UIKit)
        UIApplication.didEnterBackgroundNotification
        #else
        nil
        #endif
    }

    static var willEnterForeground: Notification.Name? {
        #if canImport(UIKit)
        UIApplication.willEnterForegroundNotification
        #else
        nil
        #endif
    }
}
