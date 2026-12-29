import ControllerCore
import Foundation

enum UpdateCheckError: LocalizedError, Equatable {
    case rateLimited
    case noPublishedRelease
    case httpError(Int)
    case invalidResponse
    case network(String)

    var errorDescription: String? {
        switch self {
        case .rateLimited:
            return "GitHub API rate limit reached. Try again later or open the releases page."
        case .noPublishedRelease:
            return "No published release found on GitHub yet."
        case let .httpError(code):
            return "GitHub returned HTTP \(code)."
        case .invalidResponse:
            return "Couldn't read release information from GitHub."
        case let .network(message):
            return message
        }
    }
}

private final class GitHubUpdateSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Reject non-HTTPS or cross-host redirects outside api.github.com.
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "api.github.com" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

struct UpdateChecker {
    private static let maxResponseBytes = 256 * 1024
    private static let delegate = GitHubUpdateSessionDelegate()
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 15
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }()

    static func checkLatestRelease(
        comparison: VersionComparison,
        completion: @escaping (Result<ReleaseUpdateStatus, UpdateCheckError>) -> Void
    ) {
        var request = URLRequest(url: LatestReleaseInfo.latestReleaseAPIURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("S-MacRDP-Controller/\(comparison.controller.displayVersion)", forHTTPHeaderField: "User-Agent")

        session.dataTask(with: request) { data, response, error in
            let result: Result<ReleaseUpdateStatus, UpdateCheckError>
            if let error {
                result = .failure(.network(error.localizedDescription))
            } else if let http = response as? HTTPURLResponse {
                switch http.statusCode {
                case 200:
                    if let data, data.count <= maxResponseBytes,
                       let release = LatestReleaseInfo.parseGitHubReleaseJSON(data) {
                        result = .success(ReleaseUpdateStatus.evaluate(comparison: comparison, latest: release))
                    } else {
                        result = .failure(.invalidResponse)
                    }
                case 404:
                    result = .failure(.noPublishedRelease)
                case 403, 429:
                    result = .failure(.rateLimited)
                default:
                    result = .failure(.httpError(http.statusCode))
                }
            } else {
                result = .failure(.invalidResponse)
            }

            DispatchQueue.main.async {
                completion(result)
            }
        }.resume()
    }
}
