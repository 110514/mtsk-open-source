import SwiftUI

/// 根导航栈在三种系统版本上的驱动方式。
///
/// 三处使用点——`PathBoundNavigationRoot`（栈容器）、`rootRouteDestination`（目的地注册）、
/// `RootNavigationCoordinator.present(_:)`（入栈）——都从 `current` 取同一个版本判定，
/// 不再各自写一套 `#available` 门槛（2026-12-15 的 16.4 分界曾因两处门槛漂移，把 16.4–16.7
/// 落到 NavigationStack 与隐藏 `NavigationLink(isActive:)` 混用的路径上）。使用点仍保留
/// 编译期 `#available(iOS 16.0, *)` 来引用 NavigationStack API，那只是 API 可用性门槛，不是版本策略。
enum RootNavigationMechanism {
    /// iOS 17+：根栈是 `NavigationStack`（不绑 path）+ `navigationDestination(item:)`。
    case presentedDestination
    /// iOS 16.x（含 16.4–16.7）：`NavigationStack(path:)` + `navigationDestination(for:)` 值注册。
    case pathDrivenStack
    /// iOS 15：`NavigationView` + 隐藏 `NavigationLink(isActive:)`。
    case legacyNavigationLink

    static var current: RootNavigationMechanism {
        if #available(iOS 17.0, *) { return .presentedDestination }
        if #available(iOS 16.0, *) { return .pathDrivenStack }
        return .legacyNavigationLink
    }

    /// 根栈是否由 `NavigationStack(path:)` 驱动（整个 iOS 16 区间）。
    /// 为真时根栈内的二级页面也走根路由值注册（`navigationCoordinator.push(route)`），
    /// 不再在页面内挂隐藏的 `NavigationLink(isActive:)`。
    static var usesPathDrivenStack: Bool {
        current == .pathDrivenStack
    }
}

@MainActor
final class RootNavigationCoordinator<Route: Hashable & Codable>: ObservableObject {
    @Published private(set) var resetRevision = 0

    @Published var path: [Route] = [] {
        didSet {
            if route != path.last {
                route = path.last
            }
        }
    }

    @Published var route: Route? {
        didSet {
            if let route {
                if path.last != route {
                    path.append(route)
                }
            } else {
                if !path.isEmpty {
                    path.removeAll()
                }
            }
        }
    }

    func present(_ route: Route) {
        resetRevision &+= 1
        guard RootNavigationMechanism.usesPathDrivenStack else {
            // iOS 17+ 原生 item 绑定和 iOS 15 的隐藏 NavigationLink 都监听 route。
            self.path = [route]
            self.route = route
            return
        }
        // iOS 16.x（含 16.4–16.7）：根栈用 NavigationStack(path:) 驱动。若上一次路由被系统
        // 手势回退而 path 绑定未同步（或用户在栈异常状态下重复点击入口），同值赋值是
        // no-op，表现为"点搜索/设置没反应，大退 App 才能进"。
        // 先清空再在下一轮 runloop 重新置位，强制栈重新走一次 push。
        if path.last == route {
            path = []
            self.route = nil
            Task { @MainActor [weak self] in
                self?.path = [route]
                self?.route = route
            }
            return
        }
        self.path = [route]
        self.route = route
    }

    func push(_ route: Route) {
        self.path.append(route)
        self.route = route
    }

    func pop() {
        if !path.isEmpty {
            path.removeLast()
        }
        self.route = path.last
    }

    func popToRoot() {
        resetPath()
    }

    func dismissPresentedRoute() {
        pop()
    }

    func resetPath() {
        resetRevision &+= 1
        path.removeAll()
        route = nil
    }

    func restorePath(from snapshot: String) {
        guard !snapshot.isEmpty,
              let data = snapshot.data(using: .utf8)
        else {
            return
        }
        if let decodedPath = try? JSONDecoder().decode([Route].self, from: data), !decodedPath.isEmpty {
            self.path = decodedPath
            self.route = decodedPath.last
            return
        }
        if let singleRoute = try? JSONDecoder().decode(Route.self, from: data) {
            self.path = [singleRoute]
            self.route = singleRoute
        }
    }

    func encodedPathSnapshot() -> String {
        let routesToEncode = !path.isEmpty ? path : (route.map { [$0] } ?? [])
        guard !routesToEncode.isEmpty,
              let data = try? JSONEncoder().encode(routesToEncode),
              let snapshot = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        return snapshot
    }
}
