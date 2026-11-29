import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum LocationUploadError: Error, LocalizedError {
    case configuration, privateRepositoryRequired, invalidFile, conflict, http(Int)
    var errorDescription: String? {
        switch self {
        case .configuration: return "Enter an owner/repository, branch, and GitHub token."
        case .privateRepositoryRequired: return "Location uploads require a private repository."
        case .invalidFile: return "The remote location file has an unexpected format; it was not overwritten."
        case .conflict: return "GitHub changed during upload. Readings remain queued for retry."
        case .http(let code): return "GitHub returned HTTP \(code). Check repository access and token permissions. Readings remain queued."
        }
    }
}

struct LocationDestination: Codable, Equatable {
    var repository: String
    var branch: String
    static let cursorSkills = Self(repository: "timeowilliams/cursor-skills", branch: "main")

    func validate() throws {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains) }),
              !branch.isEmpty, !branch.contains("\n") else { throw LocationUploadError.configuration }
    }
    func path(deviceID: UUID, day: String) -> String {
        "data/location/\(deviceID.uuidString.lowercased())/\(day).json"
    }
}

/// Small Contents API client. GET/merge/PUT is serialized; conflicts never discard observations.
struct GitHubLocationUpload {
    typealias Transport = (URLRequest) async throws -> (Data, HTTPURLResponse)
    let transport: Transport

    init(transport: @escaping Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LocationUploadError.invalidFile }
        return (data, http)
    }) { self.transport = transport }

    func upload(readings: [LocationReading], deviceID: UUID, destination: LocationDestination,
                token: String, now: Date = Date()) async throws {
        try destination.validate()
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let day = readings.first?.utcDay, readings.allSatisfy({ $0.utcDay == day }) else {
            throw LocationUploadError.configuration
        }
        // Verify visibility on every batch. Never send coordinates to a public destination.
        let (metadata, metadataResponse) = try await transport(request("repos/\(destination.repository)", token: token))
        guard metadataResponse.statusCode == 200 else { throw LocationUploadError.http(metadataResponse.statusCode) }
        struct Repo: Decodable { let `private`: Bool }
        guard try JSONDecoder().decode(Repo.self, from: metadata).private else {
            throw LocationUploadError.privateRepositoryRequired
        }
        let path = "repos/\(destination.repository)/contents/\(destination.path(deviceID: deviceID, day: day))"
        for _ in 0..<3 {
            let (data, response) = try await transport(request(path, token: token, branch: destination.branch))
            var sha: String?
            var remote = LocationDay(deviceID: deviceID, utcDay: day, uploadedAt: now, observations: [])
            if response.statusCode == 200 {
                struct File: Decodable { let sha: String; let content: String; let encoding: String }
                let file = try JSONDecoder().decode(File.self, from: data)
                guard file.encoding == "base64", let decoded = Data(base64Encoded: file.content, options: .ignoreUnknownCharacters) else {
                    throw LocationUploadError.invalidFile
                }
                remote = try LocationJSON.decoder.decode(LocationDay.self, from: decoded)
                guard remote.deviceID == deviceID, remote.utcDay == day else { throw LocationUploadError.invalidFile }
                sha = file.sha
            } else if response.statusCode != 404 {
                throw LocationUploadError.http(response.statusCode)
            }
            let merged = try remote.merging(readings, at: now)
            // A previous PUT may have succeeded just before the connection failed.
            if Set(readings.map(\.id)).isSubset(of: Set(remote.observations.map(\.id))) { return }
            struct Update: Encodable { let message: String; let content: String; let branch: String; let sha: String? }
            var put = request(path, token: token)
            put.httpMethod = "PUT"
            put.httpBody = try JSONEncoder().encode(Update(message: "Update phone location observations [skip ci]",
                content: LocationJSON.encoder.encode(merged).base64EncodedString(), branch: destination.branch, sha: sha))
            let (_, result) = try await transport(put)
            if result.statusCode == 200 || result.statusCode == 201 { return }
            if result.statusCode != 409 && result.statusCode != 422 { throw LocationUploadError.http(result.statusCode) }
        }
        throw LocationUploadError.conflict
    }

    private func request(_ path: String, token: String, branch: String? = nil) -> URLRequest {
        var components = URLComponents(url: URL(string: "https://api.github.com")!.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if let branch { components.queryItems = [URLQueryItem(name: "ref", value: branch)] }
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }
}
