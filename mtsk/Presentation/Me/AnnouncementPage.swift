import SwiftUI
import UIKit

struct AnnouncementPage: View {
    @AppStorage(AppAnnouncements.lastReadIDKey) private var lastReadAnnouncementID = ""
    @State private var didCopyWebsite = false

    private let announcement = AppAnnouncements.current

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: AppSpacing.standard) {
                    VStack(alignment: .leading, spacing: AppSpacing.small) {
                        Text(announcement.title)
                            .font(.title2.weight(.semibold))
                        Text(announcement.publishedOn)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(announcement.paragraphs, id: \.self) { paragraph in
                        Text(paragraph)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, AppSpacing.small)
            } header: {
                Text("最新公告")
            }

            Section("官方网站") {
                Link(destination: AppAnnouncements.officialWebsiteURL) {
                    HStack(spacing: AppSpacing.compact) {
                        VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                            Text("访问官网")
                                .foregroundStyle(.primary)
                            Text(AppAnnouncements.officialWebsiteURL.absoluteString)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right")
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("访问红笺墨语官网，cloudmantoua.top")
                .accessibilityIdentifier("announcement.website.open")

                Button {
                    UIPasteboard.general.string = AppAnnouncements.officialWebsiteURL.absoluteString
                    didCopyWebsite = true
                } label: {
                    Label(didCopyWebsite ? "已复制官网地址" : "复制官网地址", systemImage: didCopyWebsite ? "checkmark" : "doc.on.doc")
                }
                .accessibilityIdentifier("announcement.website.copy")
            }
        }
        .listStyle(.insetGrouped)
        .appSettingsSurface()
        .navigationTitle("公告")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            lastReadAnnouncementID = announcement.id
        }
        .pageLifecycleLog("AnnouncementPage") {
            "announcementID=\(announcement.id)"
        }
    }
}
