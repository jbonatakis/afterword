import Foundation
import CoreFoundation

struct AgentCall {
    let recording: LibraryRecording
    let id: String
    let revision: String
    init(recording: LibraryRecording, id: String, revision: String) {
        self.recording = recording; self.id = id; self.revision = revision
    }
    init(recording: LibraryRecording, id: String) throws {
        var payload: [String: Any] = ["title": recording.name, "date": AgentJSON.date(recording.date),
            "details": try AgentJSON.object(recording.details), "information_readable": recording.detailsError == nil]
        payload["speaker_display_names"] = recording.directoryLabels
        payload["duration"] = recording.duration
        if let summary = recording.summary { payload["summary"] = try AgentJSON.object(summary) }
        payload["summary_readable"] = recording.summaryError == nil
        payload["versions"] = try recording.transcripts.map { version -> [String: Any] in
            var item: [String: Any] = ["id": version.runName, "date": AgentJSON.date(version.date), "readable": version.document != nil]
            if let document = version.document {
                item["document"] = try AgentJSON.object(document)
                if document.segments.contains(where: { $0.source == .microphone }) {
                    item["microphone_label"] = TranscriptSource.microphone.label
                }
            }
            return item
        }
        self.init(recording: recording, id: id, revision: AgentJSON.hash(try AgentJSON.data(payload)))
    }
    func versionID(_ version: LibraryTranscript) -> String { version.agentVersionID(callID: id) }
    func versionInfo(_ version: LibraryTranscript) -> [String: Any] {
        ["version_id": versionID(version), "created_at": AgentJSON.date(version.date),
         "edited": version.document?.editing != nil, "readable": version.document != nil]
    }
    var summary: [String: Any] {
        var value: [String: Any] = ["call_id": id, "revision": revision, "title": recording.name,
            "scope": recording.details.scope.rawValue, "recorded_at": AgentJSON.date(recording.date), "participants": recording.participantDisplayNames,
            "tags": recording.details.tags, "has_transcript": recording.hasTranscript,
            "has_summary": recording.summary?.current != nil, "summary_readable": recording.summaryError == nil,
            "information_readable": recording.detailsError == nil]
        value["duration_seconds"] = recording.duration
        value["latest_version"] = recording.latestTranscript.map(versionInfo)
        return value
    }
    func speaker(_ paragraph: TranscriptParagraph, version: LibraryTranscript) -> String {
        recording.speakerLabel(for: paragraph, version: version)
    }
    func summaryInfo(_ version: CallSummaryVersion, includeText: Bool = false) -> [String: Any] {
        var result: [String: Any] = ["revision_id": version.id, "created_at": AgentJSON.date(version.createdAt),
                                   "author": version.author, "source_changed": version.sourceChanged(in: recording)]
        if let run = version.sourceTranscript { result["source_version_id"] = AgentJSON.hash(id + "/" + run) }
        if includeText { result["markdown"] = version.markdown }
        return result
    }
    func paragraph(_ paragraph: TranscriptParagraph, version: LibraryTranscript) -> [String: Any] {
        let speaker = speaker(paragraph, version: version)
        return ["paragraph_id": paragraph.id, "speaker": speaker, "source": paragraph.source.rawValue,
                "start_seconds": paragraph.start, "end_seconds": paragraph.end, "text": paragraph.text,
                "reference": "\(recording.name) · \(AgentJSON.date(recording.date)) · \(speaker) · \(Transcript.timestamp(paragraph.start))"]
    }
}

/// Exposes only saved content. Never accepts a caller-supplied filesystem path.
public final class AgentLibrary {
    private let boardSearch = BoardTicketSearch()
    private var index: LibrarySearchIndex?
    private var codingAttached = false
    private var indexedSources: Set<ActivitySource>?
    private var indexedFolders: [String]?
    public let directory: URL
    private var peopleURL: URL { directory.deletingLastPathComponent().appendingPathComponent("People.json") }
    public init(directory: URL = AgentAccessStore.directory) { self.directory = directory }

    private func access() throws -> AgentEvidenceAccess { try AgentEvidenceAccess(directory: directory) }

    var boardAvailable: Bool { (try? requireBoardAccess()) != nil }

    private func requireBoardAccess() throws {
        let grants = try AgentAccessStore.load(directory: directory)
        guard grants.enabled, grants.allowBoardManagement, try ActivitySourceStore.boardEnabled(directory: directory) else {
            throw AgentFailure("Task board access is disabled.")
        }
    }

    public func call(_ name: String, arguments: [String: Any]) throws -> [String: Any] {
        try AgentTools.validate(name, arguments: arguments)
        if BoardTools.names.contains(name) {
            return try BoardTools.call(name, arguments, store: TaskBoardStore(stateDirectory: directory), search: boardSearch, evidence: { try BoardEvidenceReader(directory: self.directory) }, authorize: requireBoardAccess)
        }
        let configuration = try access()
        guard configuration.enabled else {
            index?.stopSemanticSearch(); index = nil; indexedFolders = nil
            throw AgentFailure("Agent access is disabled. Enable it in Afterword Settings → Agent Access.")
        }
        let callScope = CallScope(rawValue: arguments["scope"] as? String ?? "work") ?? .work
        if callScope == .personal {
            guard configuration.permitsCalls(.personal) else {
                throw AgentFailure("Personal call access is disabled. Review Afterword Settings → Agent Access.")
            }
            if name == "search_activity",
               !["all", "calls"].contains(arguments["source"] as? String ?? "all") ||
                ["project", "branch", "repository", "item_type", "action"].contains(where: { arguments[$0] != nil }) {
                throw AgentFailure("Personal scope is available for calls only.")
            }
        }
        let roots = try configuration.recordingRoots()
        let scope = AgentJSON.hash(try AgentJSON.data(configuration.folders.sorted()))
        if indexedFolders != configuration.folders || indexedSources != configuration.sources || index?.callScope != callScope {
            index?.stopSemanticSearch()
            index = try configuration.recordingIndex(scope: callScope)
            codingAttached = false
            indexedSources = configuration.sources
            indexedFolders = configuration.folders
        }
        guard let index else { throw AgentFailure("Search index is unavailable. Retry.") }
        let codingDirectory = configuration.codingDirectory
        let codingAllowed = callScope == .work && configuration.codingAllowed
        if codingAttached != codingAllowed {
            try index.useCodingArchive(in: codingAllowed ? codingDirectory : nil)
            codingAttached = codingAllowed
        }
        let githubDirectory = configuration.githubDirectory
        let usesGitHub = ["search_activity", "get_github_item", "get_coding_session", "get_call"].contains(name)
        let github = callScope == .work && usesGitHub ? try configuration.sharedGitHub() : nil
        let grantsRevision = try github?.revision(shared: true)
        if name == "get_github_item" {
            let args = AgentArguments(arguments)
            guard let github, let id = args.string("item_id"), let hit = try github.search(shared: true, itemID: id).first else {
                throw AgentFailure("GitHub item unavailable in shared repositories.")
            }
            let actions = try github.timeline(id, shared: true)
            let revision = AgentJSON.hash(
                (grantsRevision ?? "") + (try GitHubArchive.encode(hit.item)) + (try GitHubArchive.encode(actions)))
            try args.checkRevision(revision)
            var start = 0
            if let anchor = args.string("passage_id") {
                guard let position = actions.firstIndex(where: { $0.id == anchor }) else {
                    throw AgentFailure("GitHub passage unavailable in this item.")
                }
                start = position
            }
            let textOffset = args.integer("text_offset", default: 0)
            var result = try page(Array(actions.dropFirst(start)), args: args) { Self.githubPassage($0, offset: textOffset) }
            result["item"] = Self.githubHeader(hit); result["revision"] = revision
            guard try github.revision(shared: true) == grantsRevision, try access() == configuration
            else { throw AgentFailure("GitHub access or content changed. Retry.") }
            guard try AgentJSON.data(result).count <= 1_048_576 else { throw AgentFailure("Result exceeds 1 MiB. Reduce limit.") }
            return result
        }
        if name == "get_coding_session" {
            guard codingAllowed else { throw AgentFailure("Coding session access is unavailable. Check Agent Access and imported projects.") }
            let archive = try CodingArchive(directory: codingDirectory)
            let revision = try archive.revision
            var response = try codingSession(archive, args: AgentArguments(arguments), grantsRevision: grantsRevision)
            try linkGitHubPassages(in: &response, archive: github)
            guard try github?.revision(shared: true) == grantsRevision else { throw AgentFailure("GitHub access changed. Retry.") }
            guard try archive.revision == revision, try access() == configuration else {
                throw AgentFailure("Coding session access or history changed. Retry.")
            }
            guard try AgentJSON.data(response).count <= 1_048_576 else { throw AgentFailure("Result exceeds 1 MiB. Reduce limit.") }
            return response
        }
        let activityArchive = name == "search_activity" && codingAllowed ? try CodingArchive(directory: codingDirectory) : nil
        if name == "search_activity" { try index.useGitHubArchive(in: github == nil ? nil : githubDirectory, shared: true) }
        let codingRevision = try activityArchive?.revision
        do { try index.synchronize() }
        catch { throw AgentFailure("An allowed folder could not be indexed completely. Check folder availability and file permissions, then retry. No change checkpoint was advanced.") }
        let calls = index.calls
        let revisions = Dictionary(uniqueKeysWithValues: calls.map { ($0.id, $0.revision) })
        let libraryRevision = AgentJSON.hash(try AgentJSON.data(revisions))
        let args = AgentArguments(arguments)
        var result: [String: Any]
        switch name {
        case "search_activity":
            result = try searchActivity(
                index: index, calls: calls, args: args, revision: libraryRevision + (codingRevision ?? "") + (grantsRevision ?? ""),
                archive: activityArchive)
            try linkGitHubPassages(in: &result, archive: github)
            guard try activityArchive?.revision == codingRevision else { throw AgentFailure("Coding history changed. Retry.") }
        case "list_calls":
            var searchRevision = libraryRevision
            var searchStatus = index.semanticStatus(allVersions: args.bool("all_versions"))
            var matchingHits: [String: LibrarySearchHit] = [:]
            var filtered = try filtered(calls, args: args)
            if args.string("query") != nil || args.string("speaker") != nil {
                let search = try index.hybridSearch(args.string("query") ?? "", allVersions: args.bool("all_versions"), speaker: args.string("speaker"), keywordOnly: args.string("mode") == "keyword", recordingIDs: Set(filtered.map { $0.recording.id }))
                let hits = search.hits; searchStatus = search.status
                matchingHits = Dictionary(uniqueKeysWithValues: hits.map { ($0.recordingID, $0) })
                searchRevision = AgentJSON.hash(libraryRevision + search.revision)
                let positions = Dictionary(uniqueKeysWithValues: hits.enumerated().map { ($0.element.recordingID, $0.offset) })
                filtered = filtered.filter { positions[$0.recording.id] != nil }.sorted { positions[$0.recording.id]! < positions[$1.recording.id]! }
            }
            try args.checkRevision(searchRevision)
            result = try page(filtered, args: args) { call in
                var item = call.summary
                if let hit = matchingHits[call.recording.id], let snippet = hit.snippet {
                    item["match_source"] = hit.summaryMatch ? "summary" : "transcript"
                    item["match_text"] = snippet
                }
                return item
            }
            result["library_revision"] = searchRevision
            result["search_status"] = try AgentJSON.object(searchStatus)
        case "get_call":
            let call = try find(calls, args: args); try args.checkRevision(call.revision)
            result = call.summary
            result["description"] = call.recording.details.description
            result["versions"] = call.recording.transcripts.map(call.versionInfo)
            let summaryVersions = call.recording.summary?.versions ?? []
            let selectedSummary = args.string("summary_revision_id").flatMap { id in summaryVersions.first { $0.id == id } } ?? (args.string("summary_revision_id") == nil ? summaryVersions.first : nil)
            if args.string("summary_revision_id") != nil && selectedSummary == nil { throw AgentFailure("Summary version not found. Read get_call for available summary_versions.") }
            if let selectedSummary {
                var info = call.summaryInfo(selectedSummary, includeText: true)
                let links = try githubLinks(selectedSummary.markdown, archive: github)
                if !links.isEmpty { info["related_github_items"] = links }
                result["summary"] = info
            } else {
                result["summary"] = NSNull()
            }
            let summaryPage = try page(summaryVersions, args: AgentArguments(["offset": args.integer("summary_offset", default: 0), "limit": args.integer("summary_limit", default: 40)])) { call.summaryInfo($0) }
            result["summary_versions"] = summaryPage["items"]
            result["summary_version_count"] = summaryPage["total"]
            result["next_summary_offset"] = summaryPage["next_offset"]
            result["attendees"] = call.recording.details.callAttendees.map {
                ["name": call.recording.displayName($0.name), "kind": $0.kind.rawValue, "attendance": $0.attendance.rawValue]
            }
        case "get_transcript":
            let call = try find(calls, args: args); try args.checkRevision(call.revision)
            guard call.recording.detailsError == nil else { throw AgentFailure("Call information is unreadable. Repair it in the library before retrieving resolved speakers.") }
            let versionID = args.string("version_id")
            guard let version = versionID.flatMap({ id in call.recording.transcripts.first { call.versionID($0) == id } }) ?? (versionID == nil ? call.recording.latestTranscript : nil) else {
                throw AgentFailure("Transcript version not found. Use get_call to list available versions.")
            }
            guard let document = version.document else { throw AgentFailure("The selected transcript is unreadable. Use get_call to choose another saved version.") }
            var paragraphs = document.paragraphs
            if let start = args.number("start_seconds") { paragraphs = paragraphs.filter { $0.end >= start } }
            if let end = args.number("end_seconds") { paragraphs = paragraphs.filter { $0.start <= end } }
            if let start = args.number("start_seconds"), let end = args.number("end_seconds"), start > end { throw AgentFailure("start_seconds must not exceed end_seconds.") }
            result = try page(paragraphs, args: args) { call.paragraph($0, version: version) }
            result["call"] = call.summary; result["version"] = call.versionInfo(version)
        case "search_transcripts":
            let query = args.string("query")!
            guard LibrarySearchQuery(query).expression != nil else { throw AgentFailure("query must contain a word or phrase.") }
            let filtered = try filtered(calls, args: args)
            let byID = Dictionary(uniqueKeysWithValues: filtered.map { ($0.id, $0) })
            let search = try index.hybridPassages(query, allVersions: args.bool("all_versions"), allowed: Set(byID.keys), speaker: args.string("speaker"), keywordOnly: args.string("mode") == "keyword")
            let searchRevision = AgentJSON.hash(libraryRevision + search.revision)
            try args.checkRevision(searchRevision)
            let passages = search.passages
            let offset = args.integer("offset", default: 0), limit = args.integer("limit", default: 40)
            guard offset <= passages.count else { throw AgentFailure("offset exceeds the number of results. Restart pagination.") }
            let end = min(passages.count, offset + limit)
            var paragraphsByVersion: [String: [TranscriptParagraph]] = [:]
            let items = passages[offset..<end].compactMap { passage -> [String: Any]? in
                guard let call = byID[passage.callID], let version = call.recording.transcripts.first(where: { $0.id == passage.versionID }), let document = version.document else { return nil }
                let paragraphs: [TranscriptParagraph]
                if let cached = paragraphsByVersion[version.id] { paragraphs = cached }
                else { paragraphs = document.paragraphs; paragraphsByVersion[version.id] = paragraphs }
                return ["call": call.summary, "version": call.versionInfo(version),
                    "match": call.paragraph(paragraphs[passage.matchingParagraphs[0]], version: version),
                    "matches": passage.matchingParagraphs.map { call.paragraph(paragraphs[$0], version: version) },
                    "context": passage.context.map { call.paragraph(paragraphs[$0], version: version) }]
            }
            result = ["items": items, "total": passages.count, "library_revision": searchRevision, "search_status": try AgentJSON.object(search.status)]
            if end < passages.count { result["next_offset"] = end }
            result["unreadable_call_ids"] = filtered.filter { call in
                let versions = args.bool("all_versions") ? call.recording.transcripts : Array(call.recording.transcripts.prefix(1))
                return call.recording.detailsError != nil || versions.contains { $0.document == nil }
            }.map(\.id).sorted()
        case "save_call_summary":
            guard configuration.allowSummaryWrites else { throw AgentFailure("Summary writes are disabled. Enable Allow agents to save summaries in Afterword Settings → Agent Access.") }
            let call = try find(calls, args: args); try args.checkRevision(call.revision)
            guard call.recording.detailsError == nil,
                  let version = call.recording.transcripts.first(where: { call.versionID($0) == args.string("source_version_id") }), version.document != nil else {
                throw AgentFailure("A readable source transcript is required. Read get_transcript before saving a summary.")
            }
            let saved = try CallSummaryStore.save(args.string("markdown")!, for: call.recording, source: version, author: "agent", peopleURL: peopleURL) {
                guard try self.access() == configuration,
                      roots.allSatisfy({ $0 == $0.resolvingSymlinksInPath().standardizedFileURL }),
                      roots.contains(where: { CallFileOperations.contains($0, call.recording.url) }),
                      try CallDetailsStore.load(for: call.recording.url, isDirectory: call.recording.isDirectory).scope == callScope,
                      try AgentJSON.identity(call.recording.url) == call.id else {
                    throw AgentFailure("Access or the call changed before saving. Read the call again before retrying.")
                }
            }
            var updated = call.recording; updated.summary = saved
            let updatedCall = try AgentCall(recording: updated, id: call.id)
            result = ["call": updatedCall.summary, "summary": updatedCall.summaryInfo(saved.current!, includeText: true)]
        case "get_changes":
            result = try AgentCheckpoints(directory: callScope == .personal ? directory.appendingPathComponent("Personal") : directory).changes(current: revisions, scope: scope,
                cursor: args.string("cursor"), pageToken: args.string("page_token"), limit: args.integer("limit", default: 40))
        default: throw AgentFailure("Unknown tool.")
        }
        // A running client loses access on its next request without needing to restart.
        guard try name == "save_call_summary" || access() == configuration else {
            index.stopSemanticSearch()
            throw AgentFailure("Agent access settings changed during this request. Retry.")
        }
        guard try AgentJSON.data(result).count <= 1_048_576 else {
            throw AgentFailure("Result exceeds 1 MiB. Request a smaller limit or a narrower search.")
        }
        guard try github?.revision(shared: true) == grantsRevision else {
            throw AgentFailure("GitHub access or content changed. Retry.")
        }
        return result
    }
    private func codingSession(_ archive: CodingArchive, args: AgentArguments, grantsRevision: String?) throws -> [String: Any] {
        let history = try archive.history(id: args.string("session_id")!)
        let session = history.session
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let revision = AgentJSON.hash((try encoder.encode(session)) + Data((grantsRevision ?? "").utf8))
        try args.checkRevision(revision)
        let messages = args.string("view") == "recorded" ? history.messages : history.conversation
        var start = 0
        if let id = args.string("message_id") {
            guard let position = messages.firstIndex(where: { $0.id == id }) else { throw AgentFailure("Message unavailable in this view. Try recorded.") }
            start = position
        }
        let toolIndex = args.value["tool_index"] as? Int
        let eventIndex = args.value["event_index"] as? Int
        if eventIndex != nil && toolIndex == nil { throw AgentFailure("event_index requires tool_index.") }
        if let toolIndex {
            guard args.string("message_id") != nil, args.integer("offset", default: 0) == 0,
                  messages[start].tools.indices.contains(toolIndex) else {
                throw AgentFailure("Specify a message_id and a valid tool_index in that message.")
            }
            let call = messages[start].toolCall(at: toolIndex)
            if let eventIndex, call.events?.indices.contains(eventIndex) != true { throw AgentFailure("No such tool event.") }
        }
        let textOffset = args.integer("text_offset", default: 0)
        let pageMessages = toolIndex == nil ? messages[start...] : messages[start...start]
        var response = try page(Array(pageMessages), args: args) { message in
            let text = message.text.dropFirst(textOffset)
            let excerpt = text.prefix(4096)
            var item: [String: Any] = ["message_id": message.id, "role": message.role, "text": String(excerpt), "tools": message.tools]
            if let toolIndex {
                let call = message.toolCall(at: toolIndex)
                if let eventIndex, let events = call.events {
                    var event = Self.toolDetails(events[eventIndex], index: toolIndex, full: true)
                    event["event_index"] = eventIndex
                    item["tool_calls"] = [event]
                } else {
                    item["tool_calls"] = [Self.toolDetails(call, index: toolIndex, full: true)]
                }
            } else if !message.tools.isEmpty {
                item["tool_calls"] = message.tools.indices.prefix(6).map { Self.toolDetails(message.toolCall(at: $0), index: $0, full: false) }
            }
            if excerpt.endIndex < text.endIndex { item["next_text_offset"] = textOffset + excerpt.count }
            item["timestamp"] = message.timestamp.map(AgentJSON.date)
            return item
        }
        response["session"] = try AgentJSON.object(session)
        response["revision"] = revision
        guard try AgentJSON.data(response).count <= 1_048_576 else { throw AgentFailure("Result exceeds 1 MiB. Reduce limit.") }
        return response
    }

    private static func toolDetails(_ call: CodingToolCall, index: Int, full: Bool) -> [String: Any] {
        func clip(_ value: String?, tail: Bool = false) -> String? {
            guard let value, !full, value.count > 320 else { return value }
            return tail ? "…" + value.suffix(320) : value.prefix(320) + "…"
        }
        var detail: [String: Any] = ["tool_index": index, "name": call.name, "action": call.action.rawValue]
        detail["subject"] = clip(call.subject)
        detail["preview"] = clip(call.preview)
        detail["exit_code"] = call.exitCode
        detail["result"] = call.result
        detail["test_outcome"] = call.testOutcome
        detail["diagnostic"] = clip(call.diagnostic)
        detail["output_excerpt"] = clip(call.outputExcerpt, tail: true)
        if let paths = call.additionalPaths {
            detail["additional_path_count"] = paths.count
            if full { detail["additional_paths"] = Array(paths.prefix(100)) }
        }
        if let events = call.events {
            detail["event_count"] = events.count
            if full {
                detail["events"] = events.prefix(6).enumerated().map { position, event in
                    var value = toolDetails(event, index: index, full: false)
                    value["event_index"] = position
                    return value
                }
            }
        }
        return detail
    }

    private func searchActivity(index: LibrarySearchIndex, calls: [AgentCall], args: AgentArguments, revision: String, archive: CodingArchive?) throws -> [String: Any] {
        let query = args.string("query") ?? ""
        let browse = LibrarySearchQuery(query).isEmpty
        guard browse || LibrarySearchQuery(query).expression != nil else { throw AgentFailure("Enter a search term.") }
        let from = try args.date("from"), to = try args.date("to")
        if let from, let to, from > to { throw AgentFailure("from must not be after to.") }
        let source = args.string("scope") == "personal" ? "calls" : (args.string("source") ?? "all")
        let githubFilters = ["repository", "item_type", "action"].contains { args.string($0) != nil }
        let codingFilters = args.string("project") != nil || args.string("branch") != nil
        guard !(githubFilters && codingFilters), !githubFilters || ["all", "github"].contains(source),
            !codingFilters || ["all", "coding"].contains(source)
        else { throw AgentFailure("These filters apply to different activity sources.") }
        let githubOnly = source == "github" || githubFilters
        let codingOnly = source == "coding" || codingFilters
        if codingOnly && archive == nil { throw AgentFailure("Coding session access is unavailable.") }
        let keyword = args.string("mode") == "keyword"
        var callItems: [[String: Any]] = [], codeItems: [[String: Any]] = []
        var searchRevision = revision
        var status = index.semanticStatus()
        if !codingOnly && !githubOnly {
            let filteredCalls = try filtered(calls, args: args)
            if browse {
                callItems = filteredCalls.map { call in
                    ["kind": "call", "scope": call.recording.details.scope.rawValue, "call_id": call.id, "title": call.recording.name, "date": AgentJSON.date(call.recording.date),
                     "text": String((call.recording.summary?.current?.markdown ?? call.recording.name).prefix(450))]
                }
            } else {
                let byID = Dictionary(uniqueKeysWithValues: filteredCalls.map { ($0.recording.id, $0) })
                let result = try index.hybridSearch(query, keywordOnly: keyword, recordingIDs: Set(byID.keys))
                status = result.status; searchRevision += result.revision
                callItems = result.hits.compactMap { hit in
                    guard let call = byID[hit.recordingID] else { return nil }
                    var item: [String: Any] = ["kind": "call", "scope": call.recording.details.scope.rawValue, "call_id": call.id, "title": call.recording.name,
                        "date": AgentJSON.date(call.recording.date), "text": hit.snippet ?? call.recording.name,
                        "paragraph_ids": hit.paragraphIDs, "summary_match": hit.summaryMatch]
                    item["version_id"] = call.recording.transcripts.first(where: { $0.id == hit.versionID }).map(call.versionID)
                    return item
                }
            }
        }
        if let archive, source != "calls", !githubOnly {
            let hits: [CodingHit]
            if browse {
                hits = try archive.browse(from: from, to: to, project: args.string("project"), branch: args.string("branch"))
            } else {
                let result = try index.codingSearch(query, keywordOnly: keyword, from: from, to: to, project: args.string("project"), branch: args.string("branch"))
                if codingOnly { status = result.status }
                hits = result.hits
            }
            codeItems = hits.map { hit in
                var item: [String: Any] = ["kind": "coding", "source": hit.session.source, "session_id": hit.session.id, "title": hit.session.title,
                    "project": hit.session.project, "text": hit.text, "view": hit.archived ? "recorded" : "conversation"]
                item["branch"] = hit.session.branch
                item["message_id"] = hit.messageID
                item["tool_index"] = hit.toolIndex
                item["event_index"] = hit.eventIndex
                item["date"] = hit.timestamp.map(AgentJSON.date)
                item["last_activity_at"] = hit.lastActivity.map(AgentJSON.date)
                item["tool_only_message_count"] = hit.toolOnlyMessageCount
                if hit.passages.count > 1 {
                    item["more_passages"] = hit.passages.dropFirst().map { passage in
                        var citation: [String: Any] = ["message_id": passage.messageID, "text": passage.text,
                            "view": passage.archived ? "recorded" : "conversation"]
                        citation["tool_index"] = passage.toolIndex
                        citation["event_index"] = passage.eventIndex
                        citation["date"] = passage.timestamp.map(AgentJSON.date)
                        return citation
                    }
                }
                return item
            }
        }
        var ghItems: [[String: Any]] = []
        if !codingOnly && source != "calls" {
            let found = try index.githubSearch(
                query, keywordOnly: keyword, repository: args.string("repository"), type: args.string("item_type"),
                action: args.string("action"), from: from, to: to)
            if githubOnly { status = found.status }
            ghItems = found.hits.map { hit in
                var value = Self.githubHeader(hit)
                value["date"] = AgentJSON.date(hit.date)
                value["citations"] = hit.citations.map { Self.githubPassage($0) }
                value["text"] = hit.citations.first?.text
                return value
            }
        }
        let reference = GitHubReference(query)
        let groups: [(ActivityMatch.Source, String, [[String: Any]])] = [
            (.call, "call_id", callItems), (.coding, "session_id", codeItems), (.github, "item_id", ghItems),
        ]
        var payload: [String: [String: Any]] = [:]
        let dates = ISO8601DateFormatter()
        let ranked = groups.map { kind, key, group in
            group.compactMap { item -> ActivityMatch? in
                guard let id = item[key] as? String else { return nil }
                let unique = key + ":" + id
                payload[unique] = item
                let timestamp = item["last_activity_at"] as? String ?? item["date"] as? String
                return ActivityMatch(
                    id: unique, source: kind, title: item["title"] as? String ?? "", evidence: item["text"] as? String ?? "",
                    date: timestamp.flatMap(dates.date(from:)), qualified: kind == .github && reference != nil)
            }
        }
        let items = ActivityMatch.ordered(ranked, query: query).compactMap { payload[$0.id] }
        if browse {
            status.mode = "browse"
        } else if githubOnly && reference != nil {
            status.mode = "reference"
        } else if keyword {
            status.mode = "keyword"
        }
        let coverage = [status.mode, status.model, status.state, String(status.indexed), String(status.total)].joined(separator: "|")
        searchRevision = AgentJSON.hash(searchRevision + coverage + (try AgentJSON.hash(AgentJSON.data(items))))
        try args.checkRevision(searchRevision)
        var result = try page(items, args: args) { $0 }
        result["library_revision"] = searchRevision
        result["search_status"] = try AgentJSON.object(status)
        return result
    }

    private func githubLinks(_ text: String, archive: GitHubArchive?) throws -> [[String: Any]] {
        guard let archive else { return [] }
        return try GitHubReference.qualified(in: text).compactMap { ref in
            try archive.search(ref, shared: true).first.map(Self.githubHeader)
        }
    }
    private func linkGitHubPassages(in response: inout [String: Any], archive: GitHubArchive?) throws {
        guard archive != nil, var items = response["items"] as? [[String: Any]] else { return }
        for i in items.indices where items[i]["kind"] as? String != "github" {
            var texts = [items[i]["text"] as? String ?? ""]
            if let extra = items[i]["more_passages"] as? [[String: Any]] { texts += extra.compactMap { $0["text"] as? String } }
            let links = try githubLinks(texts.joined(separator: "\n"), archive: archive)
            if !links.isEmpty { items[i]["related_github_items"] = links }
        }
        response["items"] = items
    }
    private static func githubHeader(_ hit: GitHubHit) -> [String: Any] {
        var info: [String: Any] = [
            "kind": "github", "item_id": hit.id, "repository": hit.repository, "item_type": hit.item.type, "number": hit.item.number,
            "title": hit.item.title, "author": hit.item.author, "state": hit.item.state, "url": hit.item.url,
        ]
        info["access_checked_at"] = hit.verified.map(AgentJSON.date)
        return info
    }
    private static func githubPassage(_ passage: GitHubPassage, offset: Int = 0) -> [String: Any] {
        let text = passage.text.dropFirst(offset), excerpt = text.prefix(4096)
        var value: [String: Any] = [
            "passage_id": passage.id, "action": passage.kind.rawValue, "date": AgentJSON.date(passage.date), "text": String(excerpt),
            "url": passage.url,
        ]
        value["edited_at"] = passage.edited.map(AgentJSON.date); value["verdict"] = passage.verdict
        value["path"] = passage.path; value["original_line"] = passage.line
        if excerpt.endIndex < text.endIndex { value["next_text_offset"] = offset + excerpt.count }
        return value
    }
    private func find(_ calls: [AgentCall], args: AgentArguments) throws -> AgentCall {
        guard let call = calls.first(where: { $0.id == args.string("call_id") }) else { throw AgentFailure("Call not found in the allowed folders.") }
        return call
    }
    private func filtered(_ calls: [AgentCall], args: AgentArguments) throws -> [AgentCall] {
        let from = try args.date("from"), to = try args.date("to")
        if let from, let to, from > to { throw AgentFailure("from must not be after to.") }
        return calls.filter { call in
            let value = call.recording
            if let from, value.date < from { return false }
            if let to, value.date >= to { return false }
            if let person = args.string("participant"), !(value.participantDisplayNames + value.details.participants).contains(where: { $0.localizedStandardContains(person) }) { return false }
            if let tag = args.string("tag"), !value.details.tags.contains(where: { $0.compare(tag, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) { return false }
            return true
        }
    }
    private func page<T>(_ items: [T], args: AgentArguments, transform: (T) -> [String: Any]) throws -> [String: Any] {
        let offset = args.integer("offset", default: 0), limit = args.integer("limit", default: 40)
        guard offset <= items.count else { throw AgentFailure("offset exceeds the number of results. Restart pagination.") }
        let end = min(items.count, offset + limit)
        var result: [String: Any] = ["items": items[offset..<end].map(transform), "total": items.count]
        if end < items.count { result["next_offset"] = end }
        return result
    }
}

struct AgentArguments {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
    func string(_ key: String) -> String? { value[key] as? String }
    func bool(_ key: String) -> Bool { value[key] as? Bool ?? false }
    func number(_ key: String) -> Double? { (value[key] as? NSNumber)?.doubleValue }
    func integer(_ key: String, default fallback: Int) -> Int { (value[key] as? NSNumber)?.intValue ?? fallback }
    func checkRevision(_ revision: String) throws {
        if let expected = string("expected_revision"), expected != revision { throw AgentFailure("Content changed. Restart retrieval with the current revision.") }
    }
    func date(_ key: String) throws -> Date? {
        guard let text = string(key) else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        guard let date = formatter.date(from: text) else { throw AgentFailure("\(key) must be an ISO 8601 date and time with a timezone.") }
        return date
    }
}
