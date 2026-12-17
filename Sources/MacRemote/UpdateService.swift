import Foundation
import KunUpdateKit

struct UpdateService {
  static let repoFullName = "m-tkg/macRemote"

  private let fetchLatestReleaseImpl: () async throws -> ReleaseInfo

  init() {
    let fetcher = GitHubReleaseFetcher(repoFullName: Self.repoFullName, userAgent: "MacRemote")
    fetchLatestReleaseImpl = {
      let data = try await fetcher.fetchLatestReleaseData()
      do {
        return try JSONDecoder().decode(ReleaseInfo.self, from: data)
      } catch {
        throw UpdateServiceError.invalidReleaseData
      }
    }
  }

  init(fetchLatestRelease: @escaping () async throws -> ReleaseInfo) {
    fetchLatestReleaseImpl = fetchLatestRelease
  }

  func fetchLatestRelease() async throws -> ReleaseInfo {
    try await fetchLatestReleaseImpl()
  }
}

private enum UpdateServiceError: LocalizedError {
  case invalidReleaseData

  var errorDescription: String? { L10n.string("アップデート情報を読み取れませんでした") }
}
