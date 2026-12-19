/// Where each `settings.json` key is changed in the app, so every key has exactly one home. `SettingsIndexTests` checks that it covers
/// `SettingsSchema.all` and nothing else. Grouped by what the person is trying to do: how Rick shows up and runs (General), what it thinks
/// with and spends (Brain), talking and hearing (Voice), what it may do, see and keep (Privacy), and the features that hold their own settings.
enum SettingsIndex {
    enum Home: Equatable {
        case settings(SettingsTab, section: String)
        case activity(ActivitySection, section: String)
        case connections(ConnectionsSection)
        /// Changed only by hand in ~/.rick/settings.json, or by setup itself.
        case file
    }

    static let homes: [String: Home] = [
        "custom_instructions": .settings(.general, section: "Custom instructions"),
        "auto_open_on_answer": .settings(.general, section: "Answers"),
        "notify_task_updates": .settings(.general, section: "Answers"),
        "sound_effects": .settings(.general, section: "Answers"),
        "notch_displays": .settings(.general, section: "Notch"),
        "notch_hover_opens": .settings(.general, section: "Notch"),
        "summon_shortcut": .settings(.general, section: "Notch"),
        "command_line_tool": .settings(.general, section: "Startup"),
        "search_inside_files": .settings(.general, section: "Advanced > Search"),
        "onboarding_completed": .settings(.general, section: "Advanced > Tools > Set up Rick"),
        "model": .settings(.brain, section: "Model"),
        "cloud_consent": .settings(.brain, section: "Model"),
        "cloud_base_urls": .settings(.brain, section: "Model"),
        "reasoning_effort": .settings(.brain, section: "Model"),
        "background_model": .settings(.brain, section: "Model"),
        "turn_usage_limit": .settings(.brain, section: "Usage"),
        "daily_usage_limit": .settings(.brain, section: "Usage"),
        "unattended_usage_limit": .settings(.brain, section: "Usage"),
        "spend_monthly_cap": .settings(.brain, section: "Usage"),
        "fan_out_limit": .settings(.brain, section: "Helpers working together"),
        "long_job_minutes": .settings(.brain, section: "Helpers working together"),
        "image_output": .settings(.brain, section: "Advanced > Images"),
        "image_output_models": .settings(.brain, section: "Advanced > Images"),
        "voice_enabled": .settings(.voice, section: "Talk"),
        "voice_key": .settings(.voice, section: "Talk"),
        "voice_tap_to_type": .settings(.voice, section: "Talk"),
        "voice_dictionary": .settings(.voice, section: "Talk"),
        "spoken_progress": .settings(.voice, section: "Speaking"),
        "speak_task_results": .settings(.voice, section: "Speaking"),
        "speak_proactive": .settings(.voice, section: "Speaking"),
        "approval_mode": .settings(.privacy, section: "Approvals"),
        "always_allow": .settings(.privacy, section: "Remembered permissions"),
        "cancel_window": .settings(.privacy, section: "System access"),
        "front_context": .settings(.privacy, section: "What Rick sees"),
        "browser_engine": .settings(.privacy, section: "Browser"),
        "browser_use_real_profile": .settings(.privacy, section: "Browser"),
        "browser_consent": .settings(.privacy, section: "Browser"),
        "browser_extension": .settings(.privacy, section: "Browser"),
        "audit_retention_days": .settings(.privacy, section: "Data and storage"),
        "undo_retention_days": .settings(.privacy, section: "Data and storage"),
        "sentinel_mode": .settings(.privacy, section: "Advanced > Sentinel"),
        "sentinel_allow": .settings(.privacy, section: "Advanced > Sentinel"),
        "sentinel_block": .settings(.privacy, section: "Advanced > Sentinel"),
        "shell_sandbox": .settings(.privacy, section: "Shell sandbox"),
        "memory_suggestions": .activity(.memory, section: "Learning"),
        "learn_automatically": .activity(.memory, section: "Learning"),
        "app_control": .connections(.apps),
        "safari_connector": .connections(.apps),
        "disabled_skills": .connections(.skills),
        "phone_enabled": .connections(.phone),
        "stay_reachable": .connections(.phone),
        "lid_awake": .connections(.phone),
        "always_on": .connections(.phone),
        "scripts_may_answer_approvals": .file,
    ]

    /// Nested keys share their parent's home: every `proactive.` key is in General > Proactive, every `sources.` key in Privacy > Sources, every `phone.` key in Connections > iPhone.
    static func home(of key: String) -> Home? {
        if key.hasPrefix("proactive.") { return .settings(.general, section: "Proactive") }
        if key.hasPrefix("phone.") { return .connections(.phone) }
        if key.hasPrefix("sources.") { return .settings(.privacy, section: "Sources Rick learns from") }
        return homes[key]
    }
}
