import Foundation

actor ADCCredentialManager {
    static let shared = ADCCredentialManager()
    
    private var cachedToken: String?
    private var tokenExpiration: Date?
    private var cachedQuotaProject: String?
    
    private init() {}
    
    func getAccessToken() async throws -> String {
        // Return cached token if valid (with 60s buffer)
        if let token = cachedToken, let exp = tokenExpiration, exp > Date().addingTimeInterval(60) {
            return token
        }
        
        // 1. Try to fetch via ADC JSON file (Direct refresh token flow if ~/.config/gcloud/application_default_credentials.json exists)
        let file = await fetchTokenFromADCFile()
        if case .token(let jsonToken) = file {
            self.cachedToken = jsonToken.token
            self.tokenExpiration = Date().addingTimeInterval(jsonToken.expiresIn)
            return jsonToken.token
        }
        
        // 2. Try running gcloud CLI
        if let gcloudToken = try await fetchTokenFromGCloudCLI() {
            self.cachedToken = gcloudToken
            self.tokenExpiration = Date().addingTimeInterval(3300) // ~55 minutes
            return gcloudToken
        }
        
        throw Self.noToken(after: file)
    }

    static let loginAdvice = "Please run 'gcloud auth application-default login --scopes=\"https://www.googleapis.com/auth/cloud-platform\"' (or with --client-id-file for generative-language scope) in terminal."

    /// #1871: what getting no token means, typed so `CloudAuxiliaryEngine.failureClass` reads it without matching text: a
    /// missing or refused sign-in is the person's to fix (credentials), and a token endpoint that couldn't be reached is
    /// thrown as its `URLError`, an outage. Before, all three were one untyped error, so a lapsed login blocked every
    /// guarded text as if the text had caused it.
    static func noToken(after file: FileOutcome) -> Error {
        switch file {
        case .unreachable(let error):
            return error
        case .refused:
            return APIError(message: "Application Default Credentials (ADC) were refused: the sign-in has expired or was revoked. " + loginAdvice,
                            adcFailure: .refreshRefused)
        case .noFile, .token:
            return APIError(message: "Application Default Credentials (ADC) token not found. " + loginAdvice, adcFailure: .noCredentials)
        }
    }
    
    func getQuotaProject() async -> String? {
        if let cached = cachedQuotaProject {
            return cached
        }
        
        if let envProject = ProcessInfo.processInfo.environment["GOOGLE_CLOUD_QUOTA_PROJECT"] ?? ProcessInfo.processInfo.environment["GOOGLE_CLOUD_PROJECT"], !envProject.isEmpty {
            self.cachedQuotaProject = envProject
            return envProject
        }
        
        let home = FileManager.default.homeDirectoryForCurrentUser
        let envADCPath = ProcessInfo.processInfo.environment["GOOGLE_APPLICATION_CREDENTIALS"]
        let adcURL: URL
        if let envADCPath = envADCPath, !envADCPath.isEmpty {
            adcURL = URL(fileURLWithPath: envADCPath)
        } else {
            adcURL = home.appendingPathComponent(".config/gcloud/application_default_credentials.json")
        }
        
        if FileManager.default.fileExists(atPath: adcURL.path),
           let data = try? Data(contentsOf: adcURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let quotaProject = json["quota_project_id"] as? String, !quotaProject.isEmpty {
            self.cachedQuotaProject = quotaProject
            return quotaProject
        }
        
        if let gcloudPath = findGCloudBinary() {
            if let project = try? await runGCloud(path: gcloudPath, args: ["config", "get-value", "project"]), !project.isEmpty, !project.contains(" ") {
                self.cachedQuotaProject = project
                return project
            }
        }
        
        return nil
    }
    
    func clearCache() {
        self.cachedToken = nil
        self.tokenExpiration = nil
        self.cachedQuotaProject = nil
    }
    
    struct ADCFileToken: Equatable {
        let token: String
        let expiresIn: TimeInterval
    }

    /// What the ADC file's refresh came to (#1871).
    enum FileOutcome: Equatable {
        case token(ADCFileToken)
        /// No file, or one with no refresh token (a service account's): nothing to refresh.
        case noFile
        /// The token endpoint answered and refused the refresh token: expired or revoked.
        case refused
        /// The token endpoint couldn't be reached, or answered 5xx or nothing readable.
        case unreachable(URLError)
    }

    /// #1871: the token endpoint's answer to a refresh. A 400 (`invalid_grant`), 401 or 403 refuses the sign-in; any
    /// other status (a 408 or 429 throttle, a 5xx) or a 200 with no token says nothing about it (dev-1).
    static func refreshOutcome(status: Int, body: Data) -> FileOutcome {
        if status == 200 {
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let accessToken = json["access_token"] as? String else { return .unreachable(URLError(.cannotParseResponse)) }
            return .token(ADCFileToken(token: accessToken, expiresIn: (json["expires_in"] as? Double) ?? 3600.0))
        }
        return [400, 401, 403].contains(status) ? .refused : .unreachable(URLError(.badServerResponse))
    }
    
    private func fetchTokenFromADCFile() async -> FileOutcome {
        let home = FileManager.default.homeDirectoryForCurrentUser
        
        let envADCPath = ProcessInfo.processInfo.environment["GOOGLE_APPLICATION_CREDENTIALS"]
        let adcURL: URL
        if let envADCPath = envADCPath, !envADCPath.isEmpty {
            adcURL = URL(fileURLWithPath: envADCPath)
        } else {
            adcURL = home.appendingPathComponent(".config/gcloud/application_default_credentials.json")
        }
        
        guard FileManager.default.fileExists(atPath: adcURL.path),
              let data = try? Data(contentsOf: adcURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientID = json["client_id"] as? String,
              let clientSecret = json["client_secret"] as? String,
              let refreshToken = json["refresh_token"] as? String else {
            return .noFile
        }
        
        do {
            var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            
            let bodyParams = [
                "client_id": clientID,
                "client_secret": clientSecret,
                "refresh_token": refreshToken,
                "grant_type": "refresh_token"
            ]
            let bodyString = bodyParams.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")" }.joined(separator: "&")
            request.httpBody = bodyString.data(using: .utf8)
            
            let (respData, resp) = try await URLSession.shared.data(for: request)
            return Self.refreshOutcome(status: (resp as? HTTPURLResponse)?.statusCode ?? 0, body: respData)
        } catch let error as URLError {
            return .unreachable(error)
        } catch {
            return .unreachable(URLError(.unknown))
        }
    }
    
    private func findGCloudBinary() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let possibleGCloudPaths = [
            "\(home)/google-cloud-sdk/bin/gcloud",
            "/opt/homebrew/bin/gcloud",
            "/usr/local/bin/gcloud",
            "/usr/bin/gcloud"
        ]
        
        for path in possibleGCloudPaths {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
    
    private func fetchTokenFromGCloudCLI() async throws -> String? {
        guard let binaryPath = findGCloudBinary() else {
            return nil
        }
        
        // Try `gcloud auth application-default print-access-token`
        if let token = try await runGCloud(path: binaryPath, args: ["auth", "application-default", "print-access-token"]) {
            return token
        }
        
        return nil
    }
    
    /// How long a `gcloud` token or config read may take before its process group is killed (#1272). A
    /// gcloud wedged on the network or a prompt used to hold a thread in `waitUntilExit` for good.
    static let gcloudTimeoutSeconds = 60.0

    /// The last output line of a `gcloud` run that exited 0, or nil if it failed, printed nothing, hit the
    /// deadline or was cancelled (Stop). A spawn failure throws, as before. Runs under `ProcessGroupRunner`
    /// so the deadline and a cancel kill the whole group (Invariant 4, #353, #364).
    func runGCloud(path: String, args: [String], timeoutSeconds: Double = ADCCredentialManager.gcloudTimeoutSeconds) async throws -> String? {
        var env = ProcessInfo.processInfo.environment
        let pathEnv = env["PATH"] ?? ""
        env["PATH"] = "\(NSString(string: path).deletingLastPathComponent):/usr/local/bin:/usr/bin:/bin:\(pathEnv)"
        switch await ProcessGroupRunner.capture(executable: path, arguments: args, environment: env, timeoutSeconds: timeoutSeconds) {
        case .failure(let error):
            throw error
        case .success(let output):
            guard output.status == 0, !output.timedOut, !output.killed,
                  let text = String(data: output.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return lines.last
        }
    }
}
