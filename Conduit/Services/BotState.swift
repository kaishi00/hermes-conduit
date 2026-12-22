import Foundation
import Combine

/// One bot's own state (a Hermes profile on the dashboard): its scheduled
/// jobs, its skills, toolsets and tools, and its projects first, then its
/// chat list, pins and settings, a slice at a time (the plan: "Combining
/// Hermes instances in Conduit", stage 1, the cut list's bot rows). As with
/// `ChatState`, there is one, `AppState.shownBot`, for the bot on screen,
/// never replaced: a profile switch refills it as AppState's own properties
/// were refilled. Views and tests still read it through AppState's
/// forwarders, and AppState publishes its changes as its own.
@MainActor
final class BotState: ObservableObject {

    // MARK: Scheduled jobs

    @Published var cronJobs: [CronJob] = []
    @Published var cronRuns: [CronRun] = []
    /// The job `cronRuns` is the history of (#1707).
    var cronRunsJobID: String?
    /// The newest Run history read, so an older one that lands last is dropped.
    var cronRunsLoad = 0
    /// Whether `cronRuns` holds an answer for `cronRunsJobID` yet, so the
    /// sheet says a job hasn't run only once it knows.
    @Published var cronRunsLoaded = false
    /// Why the open job's history couldn't be read, before any answer came:
    /// the sheet says so rather than that the job hasn't run.
    @Published var cronRunsFailure: String?
    @Published var cronJobsLoading = false
    @Published var cronJobActionID: String?
    /// Bumped by a job delete so a list load that started before it can't
    /// bring the deleted job back.
    var cronJobsGeneration = 0
    /// The read in flight and the list generation, profile and connection
    /// it is for. A second ask for the same list joins it.
    var cronJobsRead: (owner: String, token: UUID, task: Task<Void, Never>)?
    /// Cron jobs whose runs don't notify (AppState+CronNotifications), for
    /// the dashboard and profile in `cronMutedJobsKey`.
    @Published var cronMutedJobIDs: Set<String> = []
    @Published var cronMutedJobsKey: String?
    /// Cron jobs delivered to a Bot Chat whose report starts the bot's turn
    /// (the rest just show it), read with `cronMutedJobIDs` and keyed by
    /// the same `cronMutedJobsKey`.
    @Published var cronActingJobIDs: Set<String> = []
    /// Whether the host's Hermes shows a Bot Chat job's report without a
    /// turn (the plugin's `shows_reports`), for `cronMutedJobsKey`.
    @Published var cronShowsBotChatReports = false
    @Published var cronNotificationsChangingJobID: String?
    /// A notification read asked for while a save was in flight. The
    /// capability report can land then, so the read is repeated when the
    /// save ends instead of being dropped.
    var cronNotificationsReadDeferred = false
    /// Moves with every save, so a refresh that started before one drops its answer.
    var cronNotificationsGeneration = 0

    // MARK: Skills, toolsets and tools

    @Published var skills: [CapabilitySkill] = []
    @Published var toolsets: [CapabilityToolset] = []
    /// The active profile's tools catalog, for step rows (`ChatStepLabel`).
    @Published var toolCatalog = ToolCatalog()
    /// Whose catalog `toolCatalog` is (dashboard and profile), and the
    /// catalogs Hermes already sent this run, or is sending now.
    var toolCatalogOwner: String?
    var toolCatalogFetched: Set<String> = []
    var toolCatalogLoading: Set<String> = []
    /// The dashboard, bridge and profile the installed skills/toolsets were
    /// read from. Rows are only presentable, and their switches only act,
    /// while this equals `currentCapabilitiesOwner`: two dashboards can have
    /// a profile of the same name.
    @Published var capabilitiesOwner: CapabilitySnapshotOwner?
    /// The installed skills and toolsets shown are the ones kept from
    /// Hermes' last answer (#1533), drawn until it answers again.
    @Published var capabilitiesAreKept = false
    /// Monotonic request token for capability loads; older requests can never
    /// commit over newer ones (protects the A -> B -> A race).
    var capabilityLoadGeneration: UInt64 = 0
    /// Skill and toolset switches, written in the order flipped.
    let capabilityToggleWrites = CapabilityToggleWrites()
    @Published var mcpServers: [CapabilityMcpServer] = []

    // MARK: Projects

    @Published var projects: [ProjectSummary] = [] {
        didSet {
            projectPositionsBySessionID = nil
            projectsSeededFromSavedList = false
        }
    }
    /// The project pages came from the saved Chats list, not from Hermes:
    /// they leave with it, and say nothing yet about whether this Hermes
    /// takes new projects. Any later write to `projects` replaces them.
    var projectsSeededFromSavedList = false
    /// For each conversation id a project previews, the position of the
    /// first project that lists it. Built once per `projects` change for
    /// `knownProjectID(for:)`, which the chat list asks for every row on
    /// every render.
    var projectPositionsBySessionID: [String: Int]?
    @Published var supportsProjects = false
    /// Under All, the other listed profiles' projects as last read, through
    /// `otherProfilesProjectsClient`: a profile whose read fails keeps its
    /// rows, as All's chats do.
    @Published var otherProfilesProjects: [String: [ProjectSummary]] = [:]
    var otherProfilesProjectsClient: ObjectIdentifier?
    var otherProfilesProjectsGeneration: UInt64 = 0
    /// The newest refresh's reads of the other listed profiles, cancelled
    /// when a newer one starts.
    var otherProfilesProjectsReads: [Task<[ProjectSummary]?, Never>] = []
    /// Whether the newest refresh is still reading another profile.
    @Published var otherProfilesProjectsReading = false
    /// The other profiles whose newest read failed with no rows kept.
    @Published var otherProfilesProjectsFailed: Set<String> = []
    /// The other profiles the newest refresh read: their rows are Hermes'
    /// newest list. One whose read failed (rows kept or not), or that All
    /// left out then took back before a refresh read it, isn't here.
    @Published var otherProfilesProjectsNewestRead: Set<String> = []
    @Published var projectsLoading = false
    /// The last projects load failed for a reason other than the host not
    /// having projects (a dropped or timed-out request), so an empty list
    /// isn't "no projects".
    @Published var projectsLoadFailed = false
    /// The newest projects read failed (a dropped or timed-out request),
    /// rows kept or not; cleared by the next read that comes in.
    @Published var projectsLastReadFailed = false
    /// The projects as last read: for which profile, through which client,
    /// and when. A catalog read that changed nothing reads them again only
    /// past `projectsRereadInterval` (issue 2357).
    var projectsRead: (profile: String, client: ObjectIdentifier, at: Date)?
    var projectsRequestGeneration = 0
}
