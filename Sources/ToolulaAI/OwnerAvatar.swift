import SwiftUI
import ToolulaCore

/// Public avatars of the GitHub accounts that own local projects. Only the account name is requested, without credentials.
@MainActor
final class OwnerAvatars: ObservableObject {
    static let shared = OwnerAvatars()
    @Published private var images: [String: NSImage] = [:]
    private var owners: [String: String] = [:]
    private var loading: Set<String> = []

    func image(for project: String) -> NSImage? { owners[project].flatMap { images[$0] } }

    func load(_ project: String) async {
        if image(for: project) != nil { return }
        guard let owner = await Task.detached(priority: .utility, operation: {
            try? GitWorkbench(root: project).githubOwner()
        }).value else { return }
        owners[project] = owner
        guard images[owner] == nil, loading.insert(owner).inserted else { return }
        defer { loading.remove(owner) }
        let file = AppPaths.cacheDir("Avatars").appendingPathComponent(owner)
        // A saved avatar also works offline. Refresh it weekly.
        if let data = try? Data(contentsOf: file), let saved = NSImage(data: data) {
            images[owner] = saved
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let date, Date().timeIntervalSince(date) < 7 * 86400 { return }
        }
        guard let url = URL(string: "https://github.com/\(owner).png?size=64"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 512 * 1024, let fresh = NSImage(data: data) else { return }
        images[owner] = fresh
        try? data.write(to: file, options: .atomic)
    }
}

/// The owner's avatar, or the folder icon for a project without a GitHub remote.
struct ProjectIcon: View {
    let project: ProjectRecord
    let fallback: String
    let tint: Color
    @ObservedObject private var avatars = OwnerAvatars.shared

    var body: some View {
        Group {
            if let image = avatars.image(for: project.rootPath) {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                    .frame(width: 16, height: 16)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Image(systemName: fallback).font(.system(size: 11)).foregroundStyle(tint)
            }
        }
        .frame(width: 16)
        .accessibilityHidden(true)
        .task(id: project.rootPath) {
            if project.kind != .folder { await avatars.load(project.rootPath) }
        }
    }
}
