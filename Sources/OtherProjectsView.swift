import AppKit
import SwiftUI

/// The rest of the Senternet lineup. Which products appear comes from
/// `senternet/registry/products.json` (every product with `appearsInPortfolio`),
/// in the order chosen for CommandH; names and summaries are verbatim from
/// mattsenter.com's `projects.data.ts`, and each summary's translations from that
/// site's `projects/locales/` (Localization/*.lproj). Refresh this list when the
/// lineup changes.
struct OtherProjectsView: View {
    private struct Project: Identifiable {
        let name: String
        let summary: String
        let url: String
        let image: String   // base name in Resources/other-projects
        var id: String { name }
    }

    private static let projects: [Project] = [
        // No site: the GitHub repo is its root, like CommandH's.
        Project(name: "Despacer",
                summary: String(localized: "Copy long commands from Claude Code and Codex, and paste them in one piece."),
                url: "https://github.com/MattSenter/despacer", image: "despacer"),
        Project(name: "Weatherling",
                summary: String(localized: "Rain, snow, and autumn leaves on your Mac desktop. Weather effects, not a weather app."),
                url: "https://www.weatherling.app/from-commandh", image: "weatherling"),
        Project(name: "Burly",
                summary: String(localized: "Every link, in the right browser profile."),
                url: "https://www.burly.link/from-commandh", image: "burly"),
        Project(name: "Comoji",
                summary: String(localized: "Slack-style :emoji: autocomplete, everywhere on your Mac."),
                url: "https://www.comoji.io/from-commandh", image: "comoji"),
        Project(name: "Premail",
                summary: String(localized: "Your inbox, defended."),
                url: "https://www.premail.pro/from-commandh", image: "premail"),
        Project(name: "Highwire",
                summary: String(localized: "See beyond the headlines."),
                url: "https://www.highwire.news/from-commandh", image: "highwire"),
        Project(name: "Rashguard",
                summary: String(localized: "Know before you post: your Reddit activity and a community’s rules, side by side."),
                url: "https://www.rashguard.app/from-commandh", image: "rashguard"),
        Project(name: "StockCar",
                summary: String(localized: "A podcast of your portfolio, not the market."),
                url: "https://www.stockcar.app/from-commandh", image: "stockcar"),
        Project(name: "Orgabot",
                summary: String(localized: "Orchestrate the work, not just the agents."),
                url: "https://www.orga.bot/from-commandh", image: "orgabot"),
        // External-owned: no lander, so the root.
        Project(name: "BeeReady",
                summary: String(localized: "Lifesaving skills, one game at a time."),
                url: "https://www.beeready.buzz", image: "beeready"),
        Project(name: "SeedMatrix",
                summary: String(localized: "Every variety, every trial, one clear comparison."),
                url: "https://www.seedmatrix.com", image: "seedmatrix"),
    ]

    private let columns = [GridItem(.flexible(), spacing: 14),
                           GridItem(.flexible(), spacing: 14)]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("From the same workshop.")
                    .font(.system(size: 13, weight: .semibold))
                Text(Self.intro)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityOpenLinkAction("Matt Senter", url: Self.taggedURL(Self.introLinks[0].site))
                    .accessibilityOpenLinkAction("Senternet", url: Self.taggedURL(Self.introLinks[1].site))
            }

            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(Self.projects) { card(for: $0) }
            }
            .padding(.top, 2)
        }
    }

    private static let introLinks = [(name: "Matt Senter", site: "https://www.mattsenter.com/from-commandh"),
                                     (name: "Senternet", site: "https://www.senter.net/from-commandh")]

    /// The intro with Matt Senter and Senternet linked to their landers.
    private static var intro: AttributedString {
        var text = AttributedString(String(localized: "CommandH is one of several products Matt Senter of Senternet designs, builds, and ships end to end. Here’s the rest of the lineup."))
        for (name, site) in introLinks {
            if let range = text.range(of: name), let url = taggedURL(site) {
                text[range].link = url
                text[range].foregroundColor = Brand.accent
                text[range].underlineStyle = .single
            }
        }
        return text
    }

    private func card(for project: Project) -> some View {
        Button {
            if let url = Self.taggedURL(project.url) { NSWorkspace.shared.open(url) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                shot(for: project)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
                HStack(spacing: 5) {
                    Text(project.name)
                        .font(.system(size: 14, weight: .semibold))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Brand.accent)
                        .accessibilityHidden(true)
                }
                Text(project.summary)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: Brand.corner).fill(Brand.cardFill))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .accessibilityAddTraits(.isLink)
    }

    @ViewBuilder
    private func shot(for project: Project) -> some View {
        if let url = Bundle.main.url(forResource: project.image, withExtension: "webp", subdirectory: "other-projects"),
           let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .resizable().interpolation(.high)
                .aspectRatio(16.0 / 10.0, contentMode: .fit)
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.08))
                .aspectRatio(16.0 / 10.0, contentMode: .fit)
        }
    }

    private static func taggedURL(_ urlString: String) -> URL? {
        OutboundLink.url(urlString, campaign: "other-projects", content: "app")
    }
}
