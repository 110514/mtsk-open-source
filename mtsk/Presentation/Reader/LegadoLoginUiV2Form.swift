import SwiftUI

/// Shared by book-source and RSS login. The script decides which actions submit or close.
struct LegadoLoginUiV2Form: View {
    @StateObject private var session: LoginUiV2Session
    @State private var work: Task<Void, Never>?
    let onClosed: () -> Void

    init(
        source: LegadoBookSource,
        service: LegadoAccessActionService,
        isCurrent: @escaping () -> Bool = { true },
        onClosed: @escaping () -> Void
    ) {
        _session = StateObject(wrappedValue: LoginUiV2Session(source: source, service: service, isCurrent: isCurrent))
        self.onClosed = onClosed
    }

    var body: some View {
        Form {
            if session.isBusy || session.message != nil {
                Section {
                    if session.isBusy { ProgressView("正在处理登录…") }
                    if let message = session.message {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                ForEach(layoutLines) { line in
                    LoginUiV2FlowLine(items: line.items) { field in
                        fieldView(field.row)
                    }
                }
                if session.fields.isEmpty && !session.isBusy {
                    Button("重新加载登录表单") { perform { await session.refresh() } }
                }
            }
            Section {
                Button("清除登录状态", role: .destructive) { perform { await session.signOut() } }
                    .disabled(session.isBusy)
            } footer: {
                Text("仅清除当前书源保存的登录资料和会话。")
            }
        }
        .appSettingsSurface()
        .task { await session.start() }
        .onChange(of: session.isClosed) { closed in
            if closed { onClosed() }
        }
        .onDisappear {
            work?.cancel()
            session.invalidate()
        }
    }

    @ViewBuilder
    private func fieldView(_ row: RowUi) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch row.type {
            case RowUi.RowType.label:
                Text(row.name).font(.footnote).foregroundStyle(.secondary)
            case RowUi.RowType.button:
                if let action = row.action {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = session.secondsRemaining(for: action, at: context.date)
                        Button(remaining > 0 ? "\(row.name) (\(remaining)s)" : row.name) {
                            perform { await session.dispatch(action) }
                        }
                        .disabled(session.isBusy || remaining > 0)
                    }
                }
            case RowUi.RowType.toggle:
                if let key = row.key {
                    Toggle(row.name, isOn: Binding(
                        get: { session.values[key] == "true" },
                        set: { checked in
                            session.setValue(checked ? "true" : "false", for: key)
                            if let action = row.action { perform { await session.dispatch(action) } }
                        }
                    ))
                    .disabled(session.isBusy)
                }
            case RowUi.RowType.select:
                if let key = row.key {
                    Picker(row.name, selection: binding(for: key)) {
                        ForEach(row.options ?? [], id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .disabled(session.isBusy)
                }
            default:
                if let key = row.key {
                    Text(row.name).font(.subheadline)
                    if row.type == RowUi.RowType.password {
                        SecureField(row.hint ?? row.name, text: binding(for: key))
                            .textContentType(.password)
                            .accessibilityLabel(row.name)
                    } else {
                        TextField(row.hint ?? row.name, text: binding(for: key))
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .accessibilityLabel(row.name)
                    }
                }
            }
            if let key = row.key, let error = session.errors[key] {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .disabled(session.isBusy)
    }

    private func binding(for key: String) -> Binding<String> {
        Binding(get: { session.values[key] ?? "" }, set: { session.setValue($0, for: key) })
    }

    private func perform(_ operation: @escaping @MainActor () async -> Void) {
        guard work == nil, !session.isBusy else { return }
        work = Task {
            await operation()
            work = nil
        }
    }

    private var layoutLines: [LoginUiV2FormLine] {
        let fieldsByID = Dictionary(uniqueKeysWithValues: session.fields.map { ($0.id, $0) })
        // Reuse V1's pure flex-wrap sizing only. Bindings/actions keep the full V2 row.
        let sizingRows = session.fields.map { field in
            let style = field.row.effectiveStyle()
            return LegadoLoginUIRow(name: field.id, style: LegadoLoginUIStyle(
                layout_flexGrow: style.layout_flexGrow,
                layout_flexShrink: style.layout_flexShrink,
                layout_alignSelf: style.layout_alignSelf,
                layout_flexBasisPercent: style.layout_flexBasisPercent,
                layout_wrapBefore: style.layout_wrapBefore
            ))
        }
        return LegadoLoginFormLayout.layout(sizingRows).map { line in
            LoginUiV2FormLine(items: line.compactMap { item in
                fieldsByID[item.row.name].map { LoginUiV2FormItem(field: $0, fraction: item.fraction) }
            })
        }
    }
}

private struct LoginUiV2FormItem: Identifiable {
    let field: LoginUiV2Field
    let fraction: Double
    var id: String { field.id }
}

private struct LoginUiV2FormLine: Identifiable {
    let items: [LoginUiV2FormItem]
    var id: [String] { items.map(\.id) }
}

/// Measure content height so hints, errors and Dynamic Type aren't clipped to V1's fixed 40pt row.
private struct LoginUiV2FlowLine<Content: View>: View {
    let items: [LoginUiV2FormItem]
    @ViewBuilder let content: (LoginUiV2Field) -> Content
    @State private var height: CGFloat = 44

    var body: some View {
        GeometryReader { geometry in
            let usable = max(0, geometry.size.width - CGFloat(max(0, items.count - 1)) * 8)
            HStack(alignment: .top, spacing: 8) {
                ForEach(items) { item in
                    content(item.field)
                        .frame(width: usable * item.fraction, alignment: .leading)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { contentGeometry in
                Color.clear.preference(key: LoginUiV2Height.self, value: contentGeometry.size.height)
            })
        }
        .frame(height: height)
        .onPreferenceChange(LoginUiV2Height.self) { measured in
            if measured.isFinite && measured > 0 { height = ceil(measured) }
        }
    }
}

private struct LoginUiV2Height: PreferenceKey {
    static let defaultValue: CGFloat = 44
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
