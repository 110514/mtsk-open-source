import SwiftUI
import UIKit

/// Both settings and the drawer use these same surfaces and navigation destinations.
struct AboutCanvas<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(spacing: 20) { content }
                .padding(.horizontal, 18).padding(.bottom, 28)
                .appReadableWidth(AppWideLayout.listWidth)
        }
        .foregroundStyle(InkPaper.primaryText)
        .buttonStyle(.plain)
        .appCanvasBackgroundCompat(InkPaper.groupedCanvas)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AboutHero<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    var profile = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 12)
            .background {
                if !opaque {
                    GeometryReader { geo in
                        let dark = scheme == .dark
                        let width = geo.size.width
                        ZStack {
                            Image(dark ? "ReaderPaperYelanInk" : "ReaderPaperYelanDay")
                                .resizable().scaledToFill()
                                .frame(width: width, height: geo.size.height, alignment: .center)
                                .clipped().opacity(profile ? 0.46 : 0.76)
                            if !profile {
                                Circle().fill(dark ? Color.yellow.opacity(0.6) : AppPalette.accent.opacity(0.8))
                                    .frame(width: 27, height: 27)
                                    .position(x: width * 0.83, y: geo.size.height * 0.43)
                                AboutBirds().fill(InkPaper.primaryText.opacity(0.65))
                                    .frame(width: 52, height: 20)
                                    .position(x: width * 0.17, y: geo.size.height * 0.3)
                            }
                        }
                        .mask(LinearGradient(stops: [
                            .init(color: .clear, location: 0), .init(color: .black, location: 0.25),
                            .init(color: .black, location: 0.52), .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom))
                    }
                    .padding(.horizontal, -18).padding(.vertical, -36)
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}

private struct AboutBirds: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (x, y, span) in [(0.0, 0.55, 0.4), (0.48, 0.12, 0.3), (0.69, 0.74, 0.24)] {
            let w = rect.width * span
            let point = CGPoint(x: rect.width * x, y: rect.height * y)
            path.move(to: point)
            path.addQuadCurve(to: CGPoint(x: point.x + 0.54*w, y: point.y + 0.13*w),
                              control: CGPoint(x: point.x + 0.31*w, y: point.y - 0.04*w))
            path.addQuadCurve(to: CGPoint(x: point.x + w, y: point.y - 0.12*w),
                              control: CGPoint(x: point.x + 0.65*w, y: point.y - 0.09*w))
            path.addQuadCurve(to: CGPoint(x: point.x + 0.56*w, y: point.y + 0.26*w),
                              control: CGPoint(x: point.x + 0.74*w, y: point.y))
            path.closeSubpath()
        }
        return path
    }
}

struct AboutCard<Content: View>: View {
    let title: LocalizedStringKey?
    let content: Content

    init(_ title: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let title {
                Text(title).font(.headline).padding(.horizontal, 5).accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity)
                .background(InkPaper.cardSurface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }
}

struct AboutChevron: View {
    var external = false
    var body: some View {
        Image(systemName: external ? "arrow.up.right" : "chevron.right")
            .font(.footnote.weight(.semibold)).foregroundStyle(InkPaper.tertiaryText)
            .accessibilityHidden(true)
    }
}

struct GitHubMark: View {
    let size: CGFloat
    var body: some View {
        Image("GitHubMark").resizable().scaledToFit().frame(width: size, height: size).accessibilityHidden(true)
    }
}

private struct ContributorAvatar: View {
    let person: ContributorSnapshot.Person
    var size: CGFloat = 40

    var body: some View {
        Group {
            if let bytes = person.avatar, let image = UIImage(data: bytes) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Text(String(person.login.prefix(1)).uppercased()).font(.headline)
            }
        }
        .frame(width: size, height: size)
        .background(InkPaper.fieldFill)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(AppPalette.hairline))
        .accessibilityHidden(true)
    }
}

struct ContributorStrip: View {
    let snapshot: ContributorSnapshot

    var body: some View {
        VStack(spacing: 3) {
            NavigationLink {
                ContributorList(snapshot: snapshot)
            } label: {
                AppAdaptivePair {
                    Text("开源贡献者").font(.headline)
                } second: {
                    HStack(spacing: 4) {
                        Text("全部 \(snapshot.people.count) 人")
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    }.font(.subheadline).foregroundStyle(AppPalette.accent)
                }
                .padding(.horizontal, AppSpacing.standard)
                .appControlTarget()
            }
            .accessibilityIdentifier("about.contributors")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 4) {
                    ForEach(snapshot.people) { person in
                        NavigationLink {
                            ContributorDetail(snapshot: snapshot, person: person)
                        } label: {
                            ContributorAvatar(person: person).frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(Text(verbatim: person.login))
                        .accessibilityIdentifier("about.avatar.\(person.login)")
                    }
                }
                .padding(.horizontal, 12)
            }.frame(height: 46)
        }.padding(.top, 6).padding(.bottom, 12)
    }
}

private enum ContributionInk {
    static let added = Color(uiColor: InkPaper.dynamicUI(light: 0x087750, dark: 0x62D7A5))
    static let removed = Color(uiColor: InkPaper.dynamicUI(light: 0xB53831, dark: 0xFF8F84))
}

private struct ContributorList: View {
    let snapshot: ContributorSnapshot
    @State private var order = ContributorSnapshot.Order.commits
    @State private var showsInfo = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        AboutCanvas {
            AboutCard {
                ContributionTotals(snapshot: snapshot, person: nil)
                ContributionChart(snapshot: snapshot)
            }
            .padding(.top, 8)
            VStack(spacing: 4) {
                HStack {
                    Text("\(snapshot.people.count) 位贡献者").font(.headline)
                    Spacer()
                    Menu {
                        Picker("排序方式", selection: $order) {
                            ForEach(ContributorSnapshot.Order.allCases, id: \.self) { key in
                                Text(LocalizedStringKey(key.rawValue)).tag(key)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("按") + Text(LocalizedStringKey(order.rawValue))
                            Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                        }.frame(minHeight: 44).font(.subheadline).foregroundStyle(AppPalette.accent)
                    }
                    .accessibilityIdentifier("about.sort")
                }.padding(.horizontal, 5)
                let ordered = snapshot.sorted(by: order)
                LazyVStack(spacing: 0) {
                    ForEach(ordered) { person in
                        if person.id != ordered.first?.id { Divider().padding(.leading, 68) }
                        NavigationLink {
                            ContributorDetail(snapshot: snapshot, person: person)
                        } label: {
                            personRow(person)
                        }
                        .buttonStyle(AppRowHighlightButtonStyle())
                        .accessibilityIdentifier("contributor.\(person.login)")
                    }
                }.background(InkPaper.cardSurface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }.padding(.top, -10)
            Button { showsInfo = true } label: {
                Label("Swift 新增与删除行数 · 统计说明", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(InkPaper.secondaryText).frame(minHeight: 44)
            }
            Text("也感谢每一位反馈问题、参与测试的读者。").font(.subheadline)
            Link(destination: ContributorSnapshot.repository.appendingPathComponent("blob/main/CONTRIBUTING.md")) {
                Text("参与贡献")
                    .foregroundStyle(AppPalette.accent)
                    .appControlTarget()
            }
        }
        .navigationTitle("开源贡献者")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showsInfo = true } label: { Image(systemName: "info.circle").foregroundStyle(InkPaper.primaryText) }
                    .accessibilityLabel("统计说明").accessibilityIdentifier("about.info")
            }
        }
        .sheet(isPresented: $showsInfo) { ContributionInfo(snapshot: snapshot) }
    }

    private func personRow(_ person: ContributorSnapshot.Person) -> some View {
        HStack(spacing: 11) {
            ContributorAvatar(person: person)
            VStack(alignment: .leading, spacing: 3) {
                // 先给两项行数留整行空间。大字号时将统计值移到账号下方。
                HStack(spacing: 6) {
                    Text(verbatim: person.login).font(.body.weight(.semibold))
                        .minimumScaleFactor(typeSize.isAccessibilitySize ? 1 : 0.84)
                        .lineLimit(2).allowsTightening(true)
                    Spacer(minLength: 0)
                    if typeSize < .xxLarge { value(person).fixedSize(horizontal: true, vertical: false) }
                }
                Group {
                    if typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 3) { lineCounts(person) }
                    } else {
                        HStack(spacing: 8) { lineCounts(person) }
                    }
                }
                .font(.footnote.weight(.medium)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
                if typeSize >= .xxLarge { value(person) }
            }
            AboutChevron()
        }
        .padding(.horizontal, 15).padding(.vertical, 10).frame(minHeight: 67)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func lineCounts(_ person: ContributorSnapshot.Person) -> some View {
        Text("+\(person.additions)").foregroundStyle(ContributionInk.added)
        Text("−\(person.deletions)").foregroundStyle(ContributionInk.removed)
    }

    private func value(_ person: ContributorSnapshot.Person) -> some View {
        Group {
            switch order {
            case .commits, .name: Text("\(person.commits) 次提交")
            case .lines: Text("\(person.lines) 行")
            case .merged: Text("\(person.merged) 个 PR")
            }
        }.font(.subheadline).foregroundStyle(InkPaper.secondaryText)
    }
}

private struct ContributionChart: View {
    let snapshot: ContributorSnapshot

    var body: some View {
        let maximum = max(1, snapshot.daily.map(\.count).max() ?? 0)
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(snapshot.daily) { day in
                    NavigationLink {
                        ContributionHistory(snapshot: snapshot, day: day)
                    } label: {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(day.count == 0 ? InkPaper.separator : AppPalette.accent)
                            .frame(height: max(1, 70 * CGFloat(day.count) / CGFloat(maximum)))
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity, minHeight: 72, alignment: .bottom)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text("\(day.date)，\(day.count) 次提交"))
                    .accessibilityIdentifier("contributions.day.\(day.date)")
                }
            }
            .background {
                VStack {
                    Divider()
                    Spacer()
                    Divider()
                    Spacer()
                    Divider()
                }
            }
            NavigationLink {
                List(snapshot.daily.reversed()) { day in
                    NavigationLink {
                        ContributionHistory(snapshot: snapshot, day: day)
                    } label: {
                        AppAdaptivePair {
                            Text(day.date)
                        } second: {
                            Text("\(day.count) 次提交").monospacedDigit()
                        }
                    }
                }
                .navigationTitle("每日提交").appSettingsSurface()
            } label: {
                HStack {
                    Text(snapshot.daily.first?.label ?? "")
                    Spacer()
                    Circle().fill(AppPalette.accent).frame(width: 7, height: 7)
                    Text("每日提交")
                    Spacer()
                    Text(snapshot.daily.last?.label ?? "")
                }
                .font(.caption).foregroundStyle(InkPaper.secondaryText)
                .appControlTarget()
            }
            .accessibilityLabel("每日提交")
            .accessibilityIdentifier("contributions.days")
        }.padding(.horizontal, 18).padding(.bottom, 6)
    }
}

private struct ContributionTotals: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let snapshot: ContributorSnapshot
    let person: ContributorSnapshot.Person?

    var body: some View {
        Group {
            if typeSize >= .xxLarge {
                VStack(spacing: AppSpacing.compact) {
                    commits
                    Divider().padding(.horizontal, AppSpacing.standard)
                    merged
                }
            } else {
                HStack(spacing: 0) {
                    commits
                    Divider().frame(height: 38)
                    merged
                }
            }
        }
        .padding(.vertical, 14)
    }

    private var commits: some View {
        total(pulls: false, count: person?.commits ?? snapshot.totalCommits)
    }

    private var merged: some View {
        total(pulls: true, count: person?.merged ?? snapshot.totalMerged)
    }

    private func total(pulls: Bool, count: Int) -> some View {
        NavigationLink {
            ContributionHistory(snapshot: snapshot, person: person, showPulls: pulls)
        } label: {
            VStack(spacing: 4) {
                Text(count, format: .number).monospacedDigit().font(.title2.bold())
                Label(pulls ? "已合并 PR" : "次提交", systemImage: pulls ? "arrow.triangle.merge" : "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.footnote).foregroundStyle(InkPaper.secondaryText)
            }.frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .accessibilityIdentifier(pulls ? "contributions.pulls" : "contributions.commits")
    }
}

private struct ContributorDetail: View {
    let snapshot: ContributorSnapshot
    let person: ContributorSnapshot.Person
    @StateObject private var presenter = SystemSharePresenter()
    @State private var cannotShare = false
    @State private var showsInfo = false

    var body: some View {
        AboutCanvas {
            AboutHero(profile: true) {
                ContributorAvatar(person: person, size: 84)
                    .overlay(Circle().strokeBorder(InkPaper.cardSurface, lineWidth: 3))
                    .shadow(color: .black.opacity(0.08), radius: 5, y: 2)
                Text(verbatim: person.login).font(.title2.bold()).padding(.top, 8)
                if !person.areas.isEmpty {
                    Text(person.areas.map { String(localized: String.LocalizationValue($0)) }.joined(separator: "、"))
                        .foregroundStyle(InkPaper.secondaryText).font(.subheadline).padding(.top, 3)
                }
                Link(destination: person.profile) {
                    HStack(spacing: 7) {
                        GitHubMark(size: 19)
                        Text("GitHub 主页").font(.subheadline.weight(.semibold))
                        Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(InkPaper.groupedCanvas)
                    .padding(.horizontal, 18).frame(minHeight: 44)
                    .background(InkPaper.primaryText, in: Capsule())
                }
                .accessibilityIdentifier("contributor.profile.\(person.login)")
                .padding(.top, 12)
            }
            AboutCard {
                ContributionTotals(snapshot: snapshot, person: person)
                Divider().padding(.horizontal, 18)
                changes
            }
            recent
            Button { showsInfo = true } label: {
                Label("贡献统计说明", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(InkPaper.secondaryText).frame(minHeight: 44)
            }
        }
        .navigationTitle("贡献者详情")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    presenter.present(items: [person.profile]) {
                        if case .unavailable = $0 { cannotShare = true }
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up").foregroundStyle(InkPaper.primaryText)
                }.accessibilityLabel("分享贡献者主页").disabled(presenter.isBusy)
            }
        }
        .background(SystemShareAnchor(presenter: presenter).frame(width: 0, height: 0))
        .alert("暂时无法打开分享，请关闭其他弹窗后重试。", isPresented: $cannotShare) {
            Button("知道了", role: .cancel) {}
        }
        .sheet(isPresented: $showsInfo) { ContributionInfo(snapshot: snapshot) }
    }

    private var changes: some View {
        Button { showsInfo = true } label: {
            VStack(spacing: 10) {
                AppAdaptivePair {
                    Text("新增 +\(person.additions) 行").foregroundStyle(ContributionInk.added)
                } second: {
                    Text("删除 −\(person.deletions) 行").foregroundStyle(ContributionInk.removed)
                }
                .font(.footnote.weight(.medium)).monospacedDigit()
                GeometryReader { geo in
                    let fraction = CGFloat(person.additions) / CGFloat(max(1, person.lines))
                    let gap: CGFloat = person.additions > 0 && person.deletions > 0 ? 3 : 0
                    if person.lines == 0 {
                        Capsule().fill(InkPaper.fieldFill)
                    } else {
                        HStack(spacing: gap) {
                            RoundedRectangle(cornerRadius: 3).fill(Color.green)
                                .frame(width: max(0, geo.size.width - gap) * fraction)
                            RoundedRectangle(cornerRadius: 3).fill(Color.red)
                        }
                    }
                }.frame(height: 7)
            }.padding(16).contentShape(Rectangle())
        }.accessibilityHint("贡献统计说明")
    }

    private var recent: some View {
        let pulls = !person.pulls.isEmpty
        let records = pulls ? person.pulls : person.changes
        return VStack(spacing: 5) {
            NavigationLink {
                ContributionHistory(snapshot: snapshot, person: person, showPulls: pulls)
            } label: {
                HStack {
                    Text(pulls ? "近期合并" : "近期提交").font(.headline)
                    Spacer()
                    Text("查看全部").font(.subheadline).foregroundStyle(AppPalette.accent)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(AppPalette.accent)
                }
                .frame(minHeight: 44).padding(.horizontal, 5).contentShape(Rectangle())
            }.accessibilityIdentifier("contributor.recent")
            AboutCard {
                ForEach(records.prefix(3)) { item in
                    if item.id != records.first?.id { Divider().padding(.leading, 58) }
                    ContributionRecordRow(record: item, compact: true)
                }
            }
        }.padding(.top, -10)
    }
}

private struct ContributionRecordRow: View {
    let record: ContributorSnapshot.Record
    var author: String?
    var compact = false

    private var displayTitle: String {
        guard compact else { return record.title }
        return record.title.replacingOccurrences(
            of: #"^(feat|fix|chore|docs|test|perf|refactor|build|ci|style)(\([^)]*\))?!?:\s*"#,
            with: "", options: .regularExpression
        )
    }

    var body: some View {
        Link(destination: record.link) {
            HStack(spacing: 12) {
                let tint = record.isPull ? Color.purple : AppPalette.accent
                Image(systemName: record.isPull ? "arrow.triangle.merge" : "chevron.left.forwardslash.chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: displayTitle).font(.subheadline.weight(.medium))
                        .lineLimit(compact ? 2 : nil).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: [author, record.label, record.date].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(InkPaper.secondaryText)
                }
                Spacer(minLength: 0)
                AboutChevron(external: true)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 14).padding(.horizontal, 15)
        }
        .accessibilityIdentifier("contribution.record.\(record.key)")
    }
}

private struct ContributionHistory: View {
    let snapshot: ContributorSnapshot
    let person: ContributorSnapshot.Person?
    let day: ContributorSnapshot.Day?
    @State private var pulls: Bool

    init(snapshot: ContributorSnapshot, person: ContributorSnapshot.Person? = nil,
         day: ContributorSnapshot.Day? = nil, showPulls: Bool = false) {
        self.snapshot = snapshot
        self.person = person
        self.day = day
        _pulls = State(initialValue: showPulls)
    }

    private var entries: [(author: String, record: ContributorSnapshot.Record)] {
        let people = person.map { [$0] } ?? snapshot.people
        return people.flatMap { author in
            (pulls ? author.pulls : author.changes)
                .filter { day == nil || day?.date == $0.date }
                .map { (author.login, $0) }
        }.sorted { $0.1.date > $1.1.date }
    }

    private var historyURL: URL {
        let url = ContributorSnapshot.repository.appendingPathComponent(pulls ? "pulls" : "commits/main")
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if pulls {
            parts?.queryItems = [URLQueryItem(name: "q", value: "is:pr is:merged base:main" + (person.map { " author:\($0.login)" } ?? ""))]
        } else if let person {
            parts?.queryItems = [URLQueryItem(name: "author", value: person.login)]
        }
        return parts?.url ?? url
    }

    var body: some View {
        AboutCanvas {
            if day == nil {
                Picker("贡献类型", selection: $pulls) {
                    Text("提交").tag(false)
                    Text("已合并 PR").tag(true)
                }.pickerStyle(.segmented).padding(.top, 12)
            }
            let rows = entries
            let total = day?.count ?? (pulls ? person?.merged ?? snapshot.totalMerged : person?.commits ?? snapshot.totalCommits)
            if total == 0 {
                let emptyMessage: LocalizedStringKey = pulls ? "暂无已合并的 PR" : (day == nil ? "暂无提交记录" : "当天没有提交")
                Text(emptyMessage)
                    .foregroundStyle(InkPaper.secondaryText)
                    .padding(.top, AppSpacing.extraLarge)
            } else {
                if rows.count < total {
                    Text("已缓存 \(rows.count) 条，共 \(total) 条。完整记录请前往 GitHub。")
                        .font(.footnote).foregroundStyle(InkPaper.secondaryText)
                }
                LazyVStack(spacing: 0) {
                    ForEach(rows, id: \.record.id) { item in
                        if item.record.id != rows.first?.record.id { Divider().padding(.leading, 58) }
                        ContributionRecordRow(record: item.record, author: person == nil ? item.author : nil)
                    }
                }
                .background(InkPaper.cardSurface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            Link("在 GitHub 查看完整记录", destination: historyURL)
                .foregroundStyle(AppPalette.accent).frame(minHeight: 44)
        }
        .navigationTitle(day?.date ?? person?.login ?? String(localized: "所有贡献"))
    }
}

private struct ContributionInfo: View {
    let snapshot: ContributorSnapshot
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationRoot {
            AboutCanvas {
                VStack(alignment: .leading, spacing: 14) {
                    Text("数据来自 GitHub").font(.headline)
                    Link("main 分支 · \(snapshot.date) · \(String(snapshot.revision.prefix(7)))", destination: snapshot.source)
                        .foregroundStyle(AppPalette.accent)
                    Text("显示上次成功获取的公开数据。每日图表展示截至该次提交的 14 天，北京时间。")
                    Text("提交与合并").font(.headline)
                    Text("提交按关联的 GitHub 作者统计，不含合并提交和机器人。已合并的 PR 按发起人统计。个人参与方向按常改动的文件归纳。")
                    Text("代码改动").font(.headline)
                    Text("统计应用、小组件、共享模块和测试中的 Swift 新增与删除行数，排除首次整库导入和第三方库。修改一行计一次删除和一次新增。")
                    Text("行数只反映改动规模。代码审查、测试与问题反馈同样重要。")
                }.padding(.vertical)
            }
            .navigationTitle("统计说明")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
        .navigationViewStyle(.stack)
    }
}
