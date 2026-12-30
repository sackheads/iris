import Foundation

actor GoogleWorkspaceManager {
    static let shared = GoogleWorkspaceManager()
    
    private init() {}
    
    func getTools() -> [FunctionDeclaration] {
        return [
            // Calendar
            FunctionDeclaration(
                name: "google_calendar_list_events",
                description: "List events from one Google Calendar, soonest first: the primary calendar from now unless calendarId, timeMin or timeMax say otherwise. google_calendar_list_calendars gives the other calendars' ids.",
                parameters: Schema(
                    type: "OBJECT",
                    properties: [
                        "maxResults": Schema(type: "STRING", description: "Maximum number of events to return (default: 10)"),
                        "calendarId": Schema(type: "STRING", description: "The calendar's id (default: primary)"),
                        "timeMin": Schema(type: "STRING", description: "Earliest end time to include, RFC3339 (default: now)"),
                        "timeMax": Schema(type: "STRING", description: "Latest start time to include, RFC3339 (default: none)")
                    ],
                    required: []
                )
            ),
            FunctionDeclaration(
                name: "google_calendar_list_calendars",
                description: "List the calendars the user's Google account sees (their own, shared and subscribed): each one's id, name, whether it's primary, and the access the account has.",
                parameters: Schema(type: "OBJECT", properties: [:], required: [])
            ),
            FunctionDeclaration(
                name: "google_calendar_create_event",
                description: "Create a new event in the primary Google Calendar. Dates must be RFC3339 format (e.g. 2024-12-31T10:00:00Z).",
                parameters: Schema(
                    type: "OBJECT",
                    properties: [
                        "summary": Schema(type: "STRING", description: "Title of the event"),
                        "start": Schema(type: "STRING", description: "Start time in RFC3339 format"),
                        "end": Schema(type: "STRING", description: "End time in RFC3339 format")
                    ],
                    required: ["summary", "start", "end"]
                )
            ),
            
            // Docs
            FunctionDeclaration(
                name: "google_docs_get",
                description: "Fetch the content of a Google Document.",
                parameters: Schema(
                    type: "OBJECT",
                    properties: [
                        "documentId": Schema(type: "STRING", description: "The ID of the document")
                    ],
                    required: ["documentId"]
                )
            ),
            
            // Drive
            FunctionDeclaration(
                name: "google_drive_search",
                description: "Search Google Drive for files.",
                parameters: Schema(
                    type: "OBJECT",
                    properties: [
                        "query": Schema(type: "STRING", description: "The search query (e.g. \"name contains 'budget'\")")
                    ],
                    required: ["query"]
                )
            ),
            
            // Sheets
            FunctionDeclaration(
                name: "google_sheets_get",
                description: "Get values from a Google Sheet.",
                parameters: Schema(
                    type: "OBJECT",
                    properties: [
                        "spreadsheetId": Schema(type: "STRING", description: "The ID of the spreadsheet"),
                        "range": Schema(type: "STRING", description: "The A1 notation of the values to retrieve (e.g. 'Sheet1!A1:D5')")
                    ],
                    required: ["spreadsheetId", "range"]
                )
            ),
            
            // Gmail
            FunctionDeclaration(
                name: "gmail_list_unread",
                description: "List unread emails in the user's Gmail: each one's id, thread id, sender, subject, date and snippet.",
                parameters: Schema(
                    type: "OBJECT",
                    properties: [
                        "maxResults": Schema(type: "STRING", description: "Max results to fetch (default: 10, at most 25)")
                    ],
                    required: []
                )
            ),
            FunctionDeclaration(
                name: "gmail_search",
                description: "Search the user's Gmail with Gmail's own query syntax (e.g. \"newer_than:7d\", \"from:school.org\", \"subject:invoice\"), read mail included: each match's id, thread id, sender, subject, date and snippet. gmail_get_message reads one.",
                parameters: Schema(
                    type: "OBJECT",
                    properties: [
                        "query": Schema(type: "STRING", description: "A Gmail search query"),
                        "maxResults": Schema(type: "STRING", description: "Max results to fetch (default: 10, at most 25)")
                    ],
                    required: ["query"]
                )
            ),
            FunctionDeclaration(
                name: "gmail_get_message",
                description: "Read one Gmail message by its id: its sender, recipients, subject and date, and its text (the plain-text part, or the HTML's text), cut at 20,000 characters.",
                parameters: Schema(
                    type: "OBJECT",
                    properties: [
                        "id": Schema(type: "STRING", description: "The message id, from gmail_search or gmail_list_unread")
                    ],
                    required: ["id"]
                )
            ),
            FunctionDeclaration(
                name: "gmail_send_email",
                description: "Send an email using Gmail.",
                parameters: Schema(
                    type: "OBJECT",
                    properties: [
                        "to": Schema(type: "STRING", description: "Recipient email address"),
                        "subject": Schema(type: "STRING", description: "Subject of the email"),
                        "body": Schema(type: "STRING", description: "Body content of the email")
                    ],
                    required: ["to", "subject", "body"]
                )
            )
        ]
    }
    
    func execute(name: String, args: [String: JSONValue]) async -> String {
        switch name {
        case "google_calendar_list_events":
            return await listCalendarEvents(maxResults: args["maxResults"]?.stringValue, calendarId: args["calendarId"]?.stringValue,
                                            timeMin: args["timeMin"]?.stringValue, timeMax: args["timeMax"]?.stringValue)
        case "google_calendar_list_calendars":
            return await listCalendars()
        case "google_calendar_create_event":
            guard let summary = args["summary"]?.stringValue, let start = args["start"]?.stringValue, let end = args["end"]?.stringValue else {
                return "Error: Missing required parameters."
            }
            return await createCalendarEvent(summary: summary, start: start, end: end)
        case "google_docs_get":
            guard let documentId = args["documentId"]?.stringValue else { return "Error: Missing documentId" }
            return await getDocument(documentId: documentId)
        case "google_drive_search":
            guard let query = args["query"]?.stringValue else { return "Error: Missing query" }
            return await searchDrive(query: query)
        case "google_sheets_get":
            guard let spreadsheetId = args["spreadsheetId"]?.stringValue, let range = args["range"]?.stringValue else { return "Error: Missing parameters" }
            return await getSheetValues(spreadsheetId: spreadsheetId, range: range)
        case "gmail_list_unread":
            return await searchGmail(query: "is:unread", maxResults: args["maxResults"]?.stringValue)
        case "gmail_search":
            guard let query = args["query"]?.stringValue else { return "Error: Missing query" }
            return await searchGmail(query: query, maxResults: args["maxResults"]?.stringValue)
        case "gmail_get_message":
            guard let id = args["id"]?.stringValue else { return "Error: Missing id" }
            return await getGmailMessage(id: id)
        case "gmail_send_email":
            guard let to = args["to"]?.stringValue, let subject = args["subject"]?.stringValue, let body = args["body"]?.stringValue else {
                return "Error: Missing required parameters."
            }
            return await sendEmail(to: to, subject: subject, body: body)
        default:
            return "Error: Unknown tool \(name)"
        }
    }
    
    private func getAuthHeader() async throws -> String {
        let token = try await OAuthManager.shared.getValidAccessToken()
        return "Bearer \(token)"
    }

    /// #1921: a test's Google, answering a read's URL with a status and body, in place of OAuth and the network.
    @TaskLocal static var scopedFetch: (@Sendable (URL) async throws -> (status: Int, data: Data))?

    /// The `Authorization` value for this call's reads, or nil under a test's `scopedFetch`.
    private func readAuth() async throws -> String? {
        Self.scopedFetch == nil ? try await getAuthHeader() : nil
    }

    /// One GET with `auth`, through `scopedFetch` under a test. Nonisolated, so a search's metadata reads run side by side.
    private nonisolated static func get(_ url: URL, auth: String?) async throws -> (status: Int, data: Data) {
        if let scopedFetch { return try await scopedFetch(url) }
        var request = URLRequest(url: url)
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    /// A value for a URL's path or query, every character but the unreserved ones escaped: a calendar id's `#` and `@`,
    /// a Gmail query's `+` and `&`.
    nonisolated static func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? ""
    }

    /// A JSON string literal for `value`, so an entry's fields can be written in a fixed order.
    nonisolated static func jsonString(_ value: String) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }
    
    // MARK: - Calendar
    
    /// #1921: `calendarId` (a shared one holds `#` and `@`, escaped) and a window; left out, the primary calendar from now.
    private func listCalendarEvents(maxResults: String?, calendarId: String?, timeMin: String?, timeMax: String?) async -> String {
        do {
            let auth = try await readAuth()
            let max = Self.encoded(maxResults ?? "10")
            let from = Self.encoded(timeMin ?? ISO8601DateFormatter().string(from: Date()))
            let until = timeMax.map { "&timeMax=" + Self.encoded($0) } ?? ""
            let calendar = Self.encoded(calendarId ?? "primary")
            let urlStr = "https://www.googleapis.com/calendar/v3/calendars/\(calendar)/events?maxResults=\(max)&timeMin=\(from)\(until)&singleEvents=true&orderBy=startTime"

            guard let url = URL(string: urlStr) else {
                return "Error: Failed to construct calendar request URL."
            }
            let (status, data) = try await Self.get(url, auth: auth)
            guard status == 200 else {
                return "Failed to fetch calendar events: \(String(data: data, encoding: .utf8) ?? "Unknown")"
            }
            return String(data: data, encoding: .utf8) ?? "Unknown response"
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }

    /// #1921: the account's calendars, one entry each: id, name, primary, access.
    private func listCalendars() async -> String {
        do {
            let auth = try await readAuth()
            let (status, data) = try await Self.get(URL(string: "https://www.googleapis.com/calendar/v3/users/me/calendarList")!, auth: auth)
            guard status == 200 else {
                return "Failed to list calendars: \(String(data: data, encoding: .utf8) ?? "Unknown")"
            }
            let items = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["items"] as? [[String: Any]] ?? []
            let entries = items.map { item in
                "{\"id\": \(Self.jsonString(item["id"] as? String ?? "")), \"summary\": \(Self.jsonString(item["summary"] as? String ?? "")), "
                    + "\"primary\": \(item["primary"] as? Bool == true), \"accessRole\": \(Self.jsonString(item["accessRole"] as? String ?? ""))}"
            }
            return "{\"calendars\": [\n" + entries.map { "  " + $0 }.joined(separator: ",\n") + "\n]}"
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }
    
    private func createCalendarEvent(summary: String, start: String, end: String) async -> String {
        do {
            let authHeader = try await getAuthHeader()
            var request = URLRequest(url: URL(string: "https://www.googleapis.com/calendar/v3/calendars/primary/events")!)
            request.httpMethod = "POST"
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            
            let body: [String: Any] = [
                "summary": summary,
                "start": ["dateTime": start],
                "end": ["dateTime": end]
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return "Failed to create event: \(String(data: data, encoding: .utf8) ?? "Unknown")"
            }
            
            return "Event created successfully: \(String(data: data, encoding: .utf8) ?? "")"
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }
    
    // MARK: - Docs
    
    private func getDocument(documentId: String) async -> String {
        do {
            let authHeader = try await getAuthHeader()
            var request = URLRequest(url: URL(string: "https://docs.googleapis.com/v1/documents/\(documentId)")!)
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return "Failed to fetch document: \(String(data: data, encoding: .utf8) ?? "Unknown")"
            }
            
            return String(data: data, encoding: .utf8) ?? "Unknown response"
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }
    
    // MARK: - Drive
    
    private func searchDrive(query: String) async -> String {
        do {
            let authHeader = try await getAuthHeader()
            guard let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return "Error encoding query" }
            var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files?q=\(encodedQuery)")!)
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return "Failed to search drive: \(String(data: data, encoding: .utf8) ?? "Unknown")"
            }
            
            return String(data: data, encoding: .utf8) ?? "Unknown response"
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }
    
    // MARK: - Sheets
    
    private func getSheetValues(spreadsheetId: String, range: String) async -> String {
        do {
            let authHeader = try await getAuthHeader()
            guard let encodedRange = range.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return "Error encoding range" }
            var request = URLRequest(url: URL(string: "https://sheets.googleapis.com/v4/spreadsheets/\(spreadsheetId)/values/\(encodedRange)")!)
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return "Failed to get sheet values: \(String(data: data, encoding: .utf8) ?? "Unknown")"
            }
            
            return String(data: data, encoding: .utf8) ?? "Unknown response"
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }
    
    // MARK: - Gmail
    
    /// #1921: how many matches one search returns at most, and how many of their metadata reads run at once.
    static let searchMaxResults = 25
    static let metadataReadsAtOnce = 5
    /// #1921 (planner): where `gmail_get_message` cuts a message's text, on a line.
    static let messageTextCap = 20_000

    /// #1921: a Gmail query's matches, newest first, one entry each: `id` and `threadId` first, as `gmail_list_unread`
    /// returned before, then sender, subject, date and snippet. The metadata reads run at most `metadataReadsAtOnce` at a
    /// time, and one that fails says so in its entry without failing the search.
    private func searchGmail(query: String, maxResults: String?) async -> String {
        do {
            let auth = try await readAuth()
            let max = Swift.min(Self.searchMaxResults, Swift.max(1, Int(maxResults ?? "") ?? 10))
            let base = "https://gmail.googleapis.com/gmail/v1/users/me/messages"
            let (status, data) = try await Self.get(URL(string: "\(base)?q=\(Self.encoded(query))&maxResults=\(max)")!, auth: auth)
            guard status == 200 else {
                return "Failed to search emails: \(String(data: data, encoding: .utf8) ?? "Unknown")"
            }
            let listed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let ids = (listed["messages"] as? [[String: Any]] ?? []).compactMap { m -> (id: String, thread: String)? in
                guard let id = m["id"] as? String else { return nil }
                return (id, m["threadId"] as? String ?? "")
            }
            var entries = [String?](repeating: nil, count: ids.count)
            await withTaskGroup(of: (Int, String).self) { group in
                var next = 0
                func start() {
                    guard next < ids.count else { return }
                    let (index, message) = (next, ids[next])
                    next += 1
                    group.addTask { (index, await Self.metadataEntry(id: message.id, thread: message.thread, base: base, auth: auth)) }
                }
                for _ in 0..<Self.metadataReadsAtOnce { start() }
                while let (index, entry) = await group.next() {
                    entries[index] = entry
                    start()
                }
            }
            let estimate = listed["resultSizeEstimate"] as? Int ?? ids.count
            return "{\"messages\": [\n" + entries.compactMap { $0 }.map { "  " + $0 }.joined(separator: ",\n")
                + "\n], \"resultSizeEstimate\": \(estimate)}"
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }

    /// One match's entry, from its metadata read, or a note that the read failed.
    private nonisolated static func metadataEntry(id: String, thread: String, base: String, auth: String?) async -> String {
        let head = "{\"id\": \(jsonString(id)), \"threadId\": \(jsonString(thread)), "
        let query = "format=metadata&metadataHeaders=From&metadataHeaders=Subject&metadataHeaders=Date"
        guard let url = URL(string: "\(base)/\(encoded(id))?\(query)"),
              let reply = try? await get(url, auth: auth), reply.status == 200,
              let message = (try? JSONSerialization.jsonObject(with: reply.data)) as? [String: Any] else {
            return head + "\"error\": \"metadata unavailable\"}"
        }
        let headers = headerValues(message["payload"] as? [String: Any])
        return head + ["from", "subject", "date"].map { "\"\($0)\": \(jsonString(headers[$0] ?? ""))" }.joined(separator: ", ")
            + ", \"snippet\": \(jsonString(message["snippet"] as? String ?? ""))}"
    }

    /// A payload's headers by lowercased name, each on one line.
    nonisolated static func headerValues(_ payload: [String: Any]?) -> [String: String] {
        var values: [String: String] = [:]
        for header in payload?["headers"] as? [[String: Any]] ?? [] {
            guard let name = (header["name"] as? String)?.lowercased(), values[name] == nil, let value = header["value"] as? String else { continue }
            values[name] = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        }
        return values
    }

    /// #1921: one message's headers and text: its text/plain part, else its text/html part's text. Cut at
    /// `messageTextCap` on a line, saying where.
    private func getGmailMessage(id: String) async -> String {
        guard !id.isEmpty, id.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }) else {
            return "Error: a Gmail message id is letters and digits, as gmail_search returns it."
        }
        do {
            let auth = try await readAuth()
            let (status, data) = try await Self.get(URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages/\(id)?format=full")!, auth: auth)
            guard status == 200 else {
                return "Failed to read email: \(String(data: data, encoding: .utf8) ?? "Unknown")"
            }
            let payload = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["payload"] as? [String: Any]
            let headers = Self.headerValues(payload)
            let lines = [("From", "from"), ("To", "to"), ("Cc", "cc"), ("Subject", "subject"), ("Date", "date")]
                .compactMap { label, key in headers[key].map { "\(label): \($0)" } }
            let text = Self.part(payload, "text/plain").map { Self.decoded($0.data, charset: $0.charset) }
                ?? Self.part(payload, "text/html").map { Self.htmlText(Self.decoded($0.data, charset: $0.charset)) }
                ?? "(no text part)"
            return lines.joined(separator: "\n") + "\n\n" + Self.capped(text)
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }

    /// The first part of `mimeType` that isn't an attachment (a part with a filename, dev-3's review), depth first: its
    /// base64url body and its `Content-Type` charset, if it names one.
    nonisolated static func part(_ payload: [String: Any]?, _ mimeType: String) -> (data: String, charset: String?)? {
        guard let payload else { return nil }
        let attached = !((payload["filename"] as? String) ?? "").isEmpty
        if !attached, (payload["mimeType"] as? String)?.lowercased() == mimeType,
           let body = (payload["body"] as? [String: Any])?["data"] as? String {
            let type = headerValues(payload)["content-type"] ?? ""
            let charset = type.range(of: #"(?i)charset\s*=\s*"?([^";\s]+)"#, options: .regularExpression)
                .map { String(type[$0]).replacingOccurrences(of: #"(?i)charset\s*=\s*"?"#, with: "", options: .regularExpression) }
            return (body, charset)
        }
        for child in payload["parts"] as? [[String: Any]] ?? [] {
            if let found = part(child, mimeType) { return found }
        }
        return nil
    }

    /// Gmail's base64url body as text, in the part's charset when Foundation knows it, else UTF-8 (dev-1's and dev-3's reviews).
    nonisolated static func decoded(_ body: String, charset: String? = nil) -> String {
        var base64 = body.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return "" }
        if let charset {
            let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cf != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) {
                return text
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// An HTML body's text (planner): what `<style>`, `<script>` and `<head>` hold is dropped, then every tag, with a line
    /// break for a block's end and the common entities decoded. Hidden text stays, and the guard judges it.
    nonisolated static func htmlText(_ html: String) -> String {
        var text = html
        for pattern in [#"(?is)<head\b.*?</head\s*>"#, #"(?is)<style\b.*?</style\s*>"#, #"(?is)<script\b.*?</script\s*>"#] {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>|</(p|div|tr|li|h[1-6]|table)\s*>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        for (entity, character) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        // A numeric entity (`&#8217;`, `&#x2019;`) as its character (dev-1's review); `&amp;` last, so `&amp;lt;` stays `&lt;`.
        text = text.replacing(/&#([xX][0-9A-Fa-f]{1,6}|[0-9]{1,7});/) { match in
            let digits = match.output.1
            let value = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            return value.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? String(match.output.0)
        }
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        text = text.replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
        return text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `text` whole when it fits `messageTextCap`, else cut at the last line break before it, saying where.
    nonisolated static func capped(_ text: String) -> String {
        guard text.count > messageTextCap else { return text }
        let window = text.prefix(messageTextCap)
        let kept = window.lastIndex(of: "\n").map { String(window[..<$0]) } ?? String(window)
        let line = kept.split(separator: "\n", omittingEmptySubsequences: false).count
        return kept + "\n[cut after line \(line): \(kept.count) of the message's \(text.count) characters are shown]"
    }

    private func sendEmail(to: String, subject: String, body: String) async -> String {
        do {
            let authHeader = try await getAuthHeader()
            var request = URLRequest(url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages/send")!)
            request.httpMethod = "POST"
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            
            let rawMessage = "To: \(to)\nSubject: \(subject)\n\n\(body)"
            guard let rawData = rawMessage.data(using: .utf8) else {
                return "Error: Failed to encode email body as UTF-8."
            }
            let encodedMessage = rawData.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
                
            let jsonBody: [String: Any] = ["raw": encodedMessage]
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
            
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return "Failed to send email: \(String(data: data, encoding: .utf8) ?? "Unknown")"
            }
            
            return "Email sent successfully."
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }
}
