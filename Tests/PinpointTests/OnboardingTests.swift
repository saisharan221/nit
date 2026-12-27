import AppKit
import Testing
@testable import PinpointKit

@Suite struct OnboardingTests {
    @Test func opensItselfOnlyForPeopleNewToPinpoint() {
        var settings = PinpointSettings()
        #expect(SessionController.shouldShowOnboardingOnLaunch(settings: settings, hasExistingSessions: false))
        #expect(!SessionController.shouldShowOnboardingOnLaunch(settings: settings, hasExistingSessions: true))
        settings.hasCompletedOnboarding = true
        #expect(!SessionController.shouldShowOnboardingOnLaunch(settings: settings, hasExistingSessions: false))
        #expect(!SessionController.shouldShowOnboardingOnLaunch(settings: settings, hasExistingSessions: true))
    }

    @Test func settingsFromBeforeTheGuideHaveNotCompletedIt() throws {
        #expect(!PinpointSettings().hasCompletedOnboarding)
        let older = try JSONDecoder().decode(PinpointSettings.self, from: Data(#"{"linearTeamKey":"ENG"}"#.utf8))
        #expect(!older.hasCompletedOnboarding && older.linearTeamKey == "ENG")

        var settings = older
        settings.hasCompletedOnboarding = true
        let saved = try JSONDecoder().decode(PinpointSettings.self, from: JSONEncoder().encode(settings))
        #expect(saved == settings)
    }

    /// Settings saves its own copy, which can be older than the finished guide.
    @MainActor
    @Test func finishingPersistsAndSurvivesAnOpenSettingsWindow() throws {
        let suite = "pinpoint.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: base) }
        let settingsStore = SettingsStore(defaults: defaults)
        var settings = PinpointSettings()
        settings.webBridgeEnabled = false
        try settingsStore.save(settings)
        let controller = SessionController(store: SessionStore(baseURL: base), settingsStore: settingsStore)

        controller.completeOnboarding()
        #expect(settingsStore.load().hasCompletedOnboarding)

        settings.linearTeamKey = "ENG"
        try controller.applySettings(settings)
        #expect(settingsStore.load().linearTeamKey == "ENG")
        #expect(settingsStore.load().hasCompletedOnboarding)
    }
}
