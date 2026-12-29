import CMingaMacosCore
import Foundation

// The shell chrome of a chrome snapshot: notifications (0x99), the empty state (0xA5), config state (0x97), the menu bar (0xAD) and the committed theme (0x74).
//
// Each command replaces its surface, so each accessor copies the whole surface out. Notifications and the empty state are `nil` when no frame since the last keyframe sent them; config state and the menu bar are settings a keyframe keeps, `nil` only before the first frame sends them. The theme is the committed model's own. `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again; `nil` for `previous` stands for the empty chrome before any frame.
//
// The core refuses a frame whose identifiers made from the BEAM's atoms or counters are not UTF-8: the project home's focused id and item ids, config option names and theme preview atoms, and menu bar paths, commands and platform keys. Those read through `MingaText.string`, the same either way. The other identities are held as sent and read through `MingaText.string` too, so one that is not UTF-8 reads as empty: a notification id and its action ids, and a config option's atom value. Everything else is display text and reads through `MingaText.display`, which shows each invalid byte as U+FFFD.

extension MingaChromeSnapshot {
    // MARK: Notifications

    /// The last notification list since the last keyframe, in the BEAM's order, or `nil` when no frame since sent one.
    public var notifications: [MingaNotificationCard]? {
        var list = CMingaMacosCore.MingaNotifications()
        guard minga_chrome_snapshot_notifications(handle, &list) else { return nil }
        return (0..<list.count).compactMap { index in
            var card = CMingaMacosCore.MingaNotification()
            guard minga_chrome_snapshot_notification(handle, index, &card) else { return nil }
            let actions: [MingaNotificationCardAction] = (0..<card.action_count).compactMap { action in
                var raw = CMingaMacosCore.MingaNotificationAction()
                guard minga_chrome_snapshot_notification_action(handle, index, action, &raw) else { return nil }
                return MingaNotificationCardAction(id: MingaText.string(raw.id), label: MingaText.display(raw.label), key: MingaText.display(raw.key))
            }
            return MingaNotificationCard(
                id: MingaText.string(card.id), level: card.level, flags: card.flags,
                createdAt: card.created_at, updatedAt: card.updated_at, autoDismissMs: card.auto_dismiss_ms,
                title: MingaText.display(card.title), body: MingaText.display(card.body), source: MingaText.display(card.source),
                repeatCount: card.repeat_count, actions: actions
            )
        }
    }

    /// Whether this snapshot holds the very notification list `previous` holds.
    public func hasSameNotifications(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_notifications(handle, previous?.handle)
    }

    // MARK: Empty state

    /// The visible project home, or `nil` while it is hidden or no frame since the last keyframe sent one.
    public var emptyState: MingaEmptyState? {
        var raw = CMingaMacosCore.MingaEmptyState()
        guard minga_chrome_snapshot_empty_state(handle, &raw) else { return nil }
        let sections: [MingaEmptyStateSection] = (0..<raw.section_count).compactMap { index in
            var section = CMingaMacosCore.MingaEmptyStateSection()
            guard minga_chrome_snapshot_empty_state_section(handle, index, &section) else { return nil }
            let items: [MingaEmptyStateItem] = (0..<section.item_count).compactMap { item in
                var row = CMingaMacosCore.MingaEmptyStateItem()
                guard minga_chrome_snapshot_empty_state_item(handle, index, item, &row) else { return nil }
                return MingaEmptyStateItem(
                    kind: row.kind, id: MingaText.string(row.id), label: MingaText.display(row.label),
                    detail: MingaText.display(row.detail), meta: MingaText.display(row.meta),
                    jumpKey: MingaText.display(row.jump_key), chord: MingaText.display(row.chord),
                    icon: MingaText.display(row.icon), iconColor: row.icon_color, iconKind: row.icon_kind,
                    state: MingaText.display(row.state), stateCode: row.state_code, group: row.group,
                    flags: row.flags, needsYouCount: row.needs_you_count, workingCount: row.working_count,
                    branch: MingaText.display(row.branch), changedCount: row.changed_count,
                    openFilesCount: row.open_files_count, gitStatus: MingaText.display(row.git_status),
                    lineHint: MingaText.display(row.line_hint), dirPath: MingaText.display(row.dir_path),
                    filename: MingaText.display(row.filename), errorCount: row.error_count,
                    recencyLabel: MingaText.display(row.recency_label), targetLabel: MingaText.display(row.target_label),
                    snippet: MingaText.display(row.snippet)
                )
            }
            return MingaEmptyStateSection(
                sectionID: section.section_id, title: MingaText.display(section.title),
                empty: MingaText.display(section.empty), activeCount: section.active_count, items: items
            )
        }
        let images: [MingaHomeImage] = (0..<raw.composer_image_count).compactMap { index in
            var image = CMingaMacosCore.MingaHomeImage()
            guard minga_chrome_snapshot_home_image(handle, index, &image) else { return nil }
            return MingaHomeImage(id: image.id, name: MingaText.display(image.name))
        }
        return MingaEmptyState(
            version: raw.version, place: raw.place,
            title: MingaText.display(raw.title), path: MingaText.display(raw.path),
            projectIcon: MingaText.display(raw.project_icon), gitBranch: MingaText.display(raw.git_branch),
            gitChangedCount: raw.git_changed_count, lastCommitAge: MingaText.display(raw.last_commit_age),
            folderNote: MingaText.display(raw.folder_note), needsYouCount: raw.needs_you_count,
            workingCount: raw.working_count, reviewLabel: MingaText.display(raw.review_label),
            reviewShortcut: MingaText.display(raw.review_shortcut),
            status: MingaText.display(raw.status), note: MingaText.display(raw.note),
            focusedID: MingaText.string(raw.focused_id),
            composerFocused: raw.composer_focused != 0, composerText: MingaText.display(raw.composer_text),
            composerImageOffer: raw.composer_image_offer, composerImages: images,
            composerTargetLabel: MingaText.display(raw.composer_target_label),
            composerIsScratch: raw.composer_is_scratch != 0,
            composerPlaceholder: MingaText.display(raw.composer_placeholder),
            composerFocusHint: MingaText.display(raw.composer_focus_hint),
            modelLabel: MingaText.display(raw.model_label),
            thinkingLabel: MingaText.display(raw.thinking_label),
            providerStatus: raw.provider_status,
            installingLabel: MingaText.display(raw.installing_label),
            sections: sections
        )
    }

    /// Whether this snapshot holds the very empty state `previous` holds, hidden or not.
    public func hasSameEmptyState(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_empty_state(handle, previous?.handle)
    }

    // MARK: New project modal (0xBD)

    /// The visible window-level New project modal, or `nil` while hidden or not sent since the last keyframe.
    public var newProjectModal: MingaNewProjectModal? {
        var raw = CMingaMacosCore.MingaNewProjectModal()
        guard minga_chrome_snapshot_new_project_modal(handle, &raw) else { return nil }
        let steps: [String] = (0..<raw.step_count).compactMap { index in
            var step = CMingaMacosCore.MingaBytes()
            guard minga_chrome_snapshot_new_project_modal_step(handle, index, &step) else { return nil }
            return MingaText.display(step)
        }
        return MingaNewProjectModal(
            isExistingGit: raw.is_existing_git != 0,
            submitting: raw.submitting != 0,
            canSubmit: raw.can_submit != 0,
            title: MingaText.display(raw.title),
            pathText: MingaText.display(raw.path_text),
            resolvedPath: MingaText.display(raw.resolved_path),
            error: MingaText.display(raw.error),
            statusText: MingaText.display(raw.status_text),
            createHint: MingaText.display(raw.create_hint),
            submitLabel: MingaText.display(raw.submit_label),
            submitKey: MingaText.display(raw.submit_key),
            cancelLabel: MingaText.display(raw.cancel_label),
            cancelKey: MingaText.display(raw.cancel_key),
            steps: steps
        )
    }

    /// Whether this snapshot holds the very New project modal `previous` holds, hidden or not.
    public func hasSameNewProjectModal(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_new_project_modal(handle, previous?.handle)
    }

    // MARK: Onboarding (0xBE)

    /// The visible `Servus.` onboarding wizard, or `nil` while hidden or not sent since the last keyframe.
    public var onboarding: MingaOnboarding? {
        var raw = CMingaMacosCore.MingaOnboarding()
        guard minga_chrome_snapshot_onboarding(handle, &raw) else { return nil }

        let steps: [MingaOnboardingStep] = (0..<raw.step_count).compactMap { index in
            var s = CMingaMacosCore.MingaOnboardingStep()
            guard minga_chrome_snapshot_onboarding_step(handle, index, &s) else { return nil }
            return MingaOnboardingStep(
                id: MingaText.display(s.id),
                label: MingaText.display(s.label),
                subtitle: MingaText.display(s.subtitle),
                completed: s.completed != 0
            )
        }

        let modelOptions: [MingaOnboardingEditingModelOption] = (0..<raw.keys.option_count).compactMap { optIdx in
            var opt = CMingaMacosCore.MingaOnboardingEditingModelOption()
            guard minga_chrome_snapshot_onboarding_model_option(handle, optIdx, &opt) else { return nil }
            let hints: [MingaOnboardingKeyHint] = (0..<opt.hint_count).compactMap { hintIdx in
                var h = CMingaMacosCore.MingaOnboardingKeyHint()
                guard minga_chrome_snapshot_onboarding_model_option_hint(handle, optIdx, hintIdx, &h) else { return nil }
                return MingaOnboardingKeyHint(
                    key: MingaText.display(h.key),
                    label: MingaText.display(h.label),
                    tone: h.tone
                )
            }
            return MingaOnboardingEditingModelOption(
                id: opt.id,
                title: MingaText.display(opt.title),
                badge: MingaText.display(opt.badge),
                description: MingaText.display(opt.description),
                selected: opt.selected != 0,
                hints: hints
            )
        }

        let previewRows: [MingaOnboardingPreviewRow] = (0..<raw.keys.preview_row_count).compactMap { index in
            var r = CMingaMacosCore.MingaOnboardingPreviewRow()
            guard minga_chrome_snapshot_onboarding_preview_row(handle, index, &r) else { return nil }
            return MingaOnboardingPreviewRow(
                description: MingaText.display(r.description),
                key: MingaText.display(r.key)
            )
        }

        let paletteItems: [MingaOnboardingPaletteItem] = (0..<raw.keys.palette_item_count).compactMap { index in
            var item = CMingaMacosCore.MingaOnboardingPaletteItem()
            guard minga_chrome_snapshot_onboarding_palette_item(handle, index, &item) else { return nil }
            return MingaOnboardingPaletteItem(
                label: MingaText.display(item.label),
                key: MingaText.display(item.key),
                muted: item.muted != 0
            )
        }

        let themeOptions: [MingaOnboardingThemeOption] = (0..<raw.appearance.theme_option_count).compactMap { index in
            var opt = CMingaMacosCore.MingaOnboardingThemeOption()
            guard minga_chrome_snapshot_onboarding_theme_option(handle, index, &opt) else { return nil }
            return MingaOnboardingThemeOption(
                id: MingaText.display(opt.id),
                label: MingaText.display(opt.label),
                description: MingaText.display(opt.description),
                selected: opt.selected != 0
            )
        }

        let fontOptions: [MingaOnboardingFontOption] = (0..<raw.appearance.font_option_count).compactMap { index in
            var opt = CMingaMacosCore.MingaOnboardingFontOption()
            guard minga_chrome_snapshot_onboarding_font_option(handle, index, &opt) else { return nil }
            return MingaOnboardingFontOption(
                name: MingaText.display(opt.name),
                bundled: opt.bundled != 0,
                installed: opt.installed != 0,
                selected: opt.selected != 0
            )
        }

        let sampleLines: [MingaOnboardingConfigPreviewLine] = (0..<raw.appearance.sample_line_count).compactMap { lineIdx in
            var line = CMingaMacosCore.MingaOnboardingConfigPreviewLine()
            guard minga_chrome_snapshot_onboarding_sample_line(handle, lineIdx, &line) else { return nil }
            let tokens: [MingaOnboardingToken] = (0..<line.token_count).compactMap { tokIdx in
                var tok = CMingaMacosCore.MingaOnboardingToken()
                guard minga_chrome_snapshot_onboarding_sample_line_token(handle, lineIdx, tokIdx, &tok) else { return nil }
                return MingaOnboardingToken(text: MingaText.display(tok.text), tone: tok.tone)
            }
            return MingaOnboardingConfigPreviewLine(
                lineNumber: line.line_number,
                isActiveStep: line.is_active_step != 0,
                twistKind: line.twist_kind,
                tokens: tokens
            )
        }

        let configPreviewLines: [MingaOnboardingConfigPreviewLine] = (0..<raw.config_preview_line_count).compactMap { lineIdx in
            var line = CMingaMacosCore.MingaOnboardingConfigPreviewLine()
            guard minga_chrome_snapshot_onboarding_config_line(handle, lineIdx, &line) else { return nil }
            let tokens: [MingaOnboardingToken] = (0..<line.token_count).compactMap { tokIdx in
                var tok = CMingaMacosCore.MingaOnboardingToken()
                guard minga_chrome_snapshot_onboarding_config_line_token(handle, lineIdx, tokIdx, &tok) else { return nil }
                return MingaOnboardingToken(text: MingaText.display(tok.text), tone: tok.tone)
            }
            return MingaOnboardingConfigPreviewLine(
                lineNumber: line.line_number,
                isActiveStep: line.is_active_step != 0,
                twistKind: line.twist_kind,
                tokens: tokens
            )
        }

        let aiPlugins: [MingaOnboardingAiPlugin] = (0..<raw.ai.plugin_count).compactMap { index in
            var p = CMingaMacosCore.MingaOnboardingAiPlugin()
            guard minga_chrome_snapshot_onboarding_ai_plugin(handle, index, &p) else { return nil }
            return MingaOnboardingAiPlugin(
                id: MingaText.display(p.id),
                name: MingaText.display(p.name),
                description: MingaText.display(p.description),
                cliName: MingaText.display(p.cli_name),
                cliStatus: p.cli_status,
                cliStatusText: MingaText.display(p.cli_status_text),
                installGuidance: MingaText.display(p.install_guidance),
                selected: p.selected != 0,
                restartHint: MingaText.display(p.restart_hint)
            )
        }

        let apiKeyProviders: [MingaOnboardingApiKeyProvider] = (0..<raw.ai.api_key_provider_count).compactMap { index in
            var p = CMingaMacosCore.MingaOnboardingApiKeyProvider()
            guard minga_chrome_snapshot_onboarding_api_key_provider(handle, index, &p) else { return nil }
            return MingaOnboardingApiKeyProvider(
                id: MingaText.display(p.id),
                label: MingaText.display(p.label),
                placeholder: MingaText.display(p.placeholder)
            )
        }

        let savedApiKeys: [MingaOnboardingSavedApiKey] = (0..<raw.ai.saved_api_key_count).compactMap { index in
            var k = CMingaMacosCore.MingaOnboardingSavedApiKey()
            guard minga_chrome_snapshot_onboarding_saved_api_key(handle, index, &k) else { return nil }
            return MingaOnboardingSavedApiKey(
                providerID: MingaText.display(k.provider_id),
                providerLabel: MingaText.display(k.provider_label),
                maskedValue: MingaText.display(k.masked_value)
            )
        }

        let discoveredModels: [MingaOnboardingGatewayModel] = (0..<raw.ai.gateway.discovered_model_count).compactMap { index in
            var m = CMingaMacosCore.MingaOnboardingGatewayModel()
            guard minga_chrome_snapshot_onboarding_gateway_discovered_model(handle, index, &m) else { return nil }
            return MingaOnboardingGatewayModel(
                id: MingaText.display(m.id),
                selected: m.selected != 0,
                tools: m.tools != 0,
                contextWindow: m.context_window,
                maxOutput: m.max_output
            )
        }

        let manualModels: [MingaOnboardingGatewayModel] = (0..<raw.ai.gateway.manual_model_count).compactMap { index in
            var m = CMingaMacosCore.MingaOnboardingGatewayModel()
            guard minga_chrome_snapshot_onboarding_gateway_manual_model(handle, index, &m) else { return nil }
            return MingaOnboardingGatewayModel(
                id: MingaText.display(m.id),
                selected: m.selected != 0,
                tools: m.tools != 0,
                contextWindow: m.context_window,
                maxOutput: m.max_output
            )
        }

        let mcpHarnesses: [MingaOnboardingMcpHarness] = (0..<raw.integrations.harness_count).compactMap { index in
            var h = CMingaMacosCore.MingaOnboardingMcpHarness()
            guard minga_chrome_snapshot_onboarding_mcp_harness(handle, index, &h) else { return nil }
            return MingaOnboardingMcpHarness(
                id: MingaText.display(h.id),
                label: MingaText.display(h.label),
                detected: h.detected != 0,
                selectable: h.selectable != 0,
                selected: h.selected != 0,
                installHint: MingaText.display(h.install_hint),
                result: h.result,
                resultDetail: MingaText.display(h.result_detail)
            )
        }

        let remoteHosts: [MingaOnboardingRemoteHost] = (0..<raw.integrations.remote_host_count).compactMap { index in
            var r = CMingaMacosCore.MingaOnboardingRemoteHost()
            guard minga_chrome_snapshot_onboarding_remote_host(handle, index, &r) else { return nil }
            return MingaOnboardingRemoteHost(
                id: MingaText.display(r.id),
                display: MingaText.display(r.display),
                host: MingaText.display(r.host),
                user: MingaText.display(r.user),
                hasPort: r.has_port != 0,
                port: r.port
            )
        }

        let extensions: [MingaOnboardingExtensionOption] = (0..<raw.extras.extension_count).compactMap { index in
            var e = CMingaMacosCore.MingaOnboardingExtensionOption()
            guard minga_chrome_snapshot_onboarding_extension(handle, index, &e) else { return nil }
            return MingaOnboardingExtensionOption(
                id: MingaText.display(e.id),
                label: MingaText.display(e.label),
                recommended: e.recommended != 0,
                selected: e.selected != 0,
                supportsHex: e.supports_hex != 0,
                supportedSourcesNote: MingaText.display(e.supported_sources_note)
            )
        }

        let finishTasks: [MingaOnboardingFinishTask] = (0..<raw.extras.finish_task_count).compactMap { index in
            var t = CMingaMacosCore.MingaOnboardingFinishTask()
            guard minga_chrome_snapshot_onboarding_finish_task(handle, index, &t) else { return nil }
            return MingaOnboardingFinishTask(
                id: MingaText.display(t.id),
                label: MingaText.display(t.label),
                status: t.status,
                detail: MingaText.display(t.detail)
            )
        }

        return MingaOnboarding(
            stepIndex: raw.step_index,
            steps: steps,
            header: MingaOnboardingHeader(
                headerSubtitle: MingaText.display(raw.header.header_subtitle),
                configPathDisplay: MingaText.display(raw.header.config_path_display),
                saveError: MingaText.display(raw.header.save_error),
                statusLabel: MingaText.display(raw.header.status_label)
            ),
            keys: MingaOnboardingKeysSection(
                editingModel: raw.keys.editing_model,
                options: modelOptions,
                previewTitle: MingaText.display(raw.keys.preview_title),
                previewBadge: MingaText.display(raw.keys.preview_badge),
                previewRows: previewRows,
                paletteTitle: MingaText.display(raw.keys.palette_title),
                paletteCrumb: MingaText.display(raw.keys.palette_crumb),
                paletteItems: paletteItems
            ),
            appearance: MingaOnboardingAppearanceSection(
                theme: MingaText.display(raw.appearance.theme),
                themeOptions: themeOptions,
                fontFamily: MingaText.display(raw.appearance.font_family),
                fontOptions: fontOptions,
                customFontSelected: raw.appearance.custom_font_selected != 0,
                customFontText: MingaText.display(raw.appearance.custom_font_text),
                customFontFocused: raw.appearance.custom_font_focused != 0,
                customFontStatus: raw.appearance.custom_font_status,
                customFontStatusText: MingaText.display(raw.appearance.custom_font_status_text),
                fontSize: raw.appearance.font_size,
                fontLigatures: raw.appearance.font_ligatures != 0,
                fontZoomHint: MingaText.display(raw.appearance.font_zoom_hint),
                ligatureSample: MingaText.display(raw.appearance.ligature_sample),
                sampleLines: sampleLines
            ),
            configPreviewLines: configPreviewLines,
            nav: MingaOnboardingNav(
                canBack: raw.nav.can_back != 0,
                canNext: raw.nav.can_next != 0,
                nextLabel: MingaText.display(raw.nav.next_label),
                nextKey: MingaText.display(raw.nav.next_key),
                backLabel: MingaText.display(raw.nav.back_label),
                backKey: MingaText.display(raw.nav.back_key),
                skipLabel: MingaText.display(raw.nav.skip_label),
                skipKey: MingaText.display(raw.nav.skip_key),
                footerMoveKey: MingaText.display(raw.nav.footer_move_key),
                footerMoveLabel: MingaText.display(raw.nav.footer_move_label),
                footerNextKey: MingaText.display(raw.nav.footer_next_key),
                footerNextLabel: MingaText.display(raw.nav.footer_next_label)
            ),
            ai: MingaOnboardingAiSection(
                plugins: aiPlugins,
                appleIntelligence: MingaOnboardingAppleIntelligence(
                    visible: raw.ai.apple_intelligence.visible != 0,
                    status: raw.ai.apple_intelligence.status,
                    reason: MingaText.display(raw.ai.apple_intelligence.reason),
                    selected: raw.ai.apple_intelligence.selected != 0,
                    canToggle: raw.ai.apple_intelligence.can_toggle != 0,
                    sourceLabel: MingaText.display(raw.ai.apple_intelligence.source_label),
                    label: MingaText.display(raw.ai.apple_intelligence.label)
                ),
                oauth: MingaOnboardingOAuthState(
                    status: raw.ai.oauth.status,
                    error: MingaText.display(raw.ai.oauth.error),
                    statusLabel: MingaText.display(raw.ai.oauth.status_label),
                    actionLabel: MingaText.display(raw.ai.oauth.action_label)
                ),
                apiKeyProviders: apiKeyProviders,
                savedApiKeys: savedApiKeys,
                gateway: MingaOnboardingGateway(
                    expanded: raw.ai.gateway.expanded != 0,
                    hasExisting: raw.ai.gateway.has_existing != 0,
                    existingGuidance: MingaText.display(raw.ai.gateway.existing_guidance),
                    name: MingaText.display(raw.ai.gateway.name),
                    baseURL: MingaText.display(raw.ai.gateway.base_url),
                    hasToken: raw.ai.gateway.has_token != 0,
                    verifyStatus: raw.ai.gateway.verify_status,
                    verifyError: MingaText.display(raw.ai.gateway.verify_error),
                    validationError: MingaText.display(raw.ai.gateway.validation_error),
                    discoveredModels: discoveredModels,
                    manualModels: manualModels,
                    canVerify: raw.ai.gateway.can_verify != 0,
                    hasDraft: raw.ai.gateway.has_draft != 0
                ),
                credentialsNote: MingaText.display(raw.ai.credentials_note),
                configPreviewFootnote: MingaText.display(raw.ai.config_preview_footnote)
            ),
            finish: MingaOnboardingFinishResult(
                phase: raw.finish.phase,
                applyOutcome: raw.finish.apply_outcome,
                statusText: MingaText.display(raw.finish.status_text),
                recoveryText: MingaText.display(raw.finish.recovery_text),
                restartSummary: MingaText.display(raw.finish.restart_summary),
                canRetry: raw.finish.can_retry != 0,
                canOpenHome: raw.finish.can_open_home != 0,
                canContinueToHome: raw.finish.can_continue_to_home != 0
            ),
            integrations: MingaOnboardingIntegrationsSection(
                mcpMode: raw.integrations.mcp_mode,
                mcpSummary: MingaText.display(raw.integrations.mcp_summary),
                harnesses: mcpHarnesses,
                remoteHosts: remoteHosts,
                remoteDraft: MingaText.display(raw.integrations.remote_draft),
                canAddRemote: raw.integrations.can_add_remote != 0,
                remoteError: MingaText.display(raw.integrations.remote_error)
            ),
            extras: MingaOnboardingExtrasSection(
                installCli: raw.extras.install_cli != 0,
                cliAlreadyInstalled: raw.extras.cli_already_installed != 0,
                cliStatusNote: MingaText.display(raw.extras.cli_status_note),
                approvalMode: raw.extras.approval_mode,
                sandboxEnabled: raw.extras.sandbox_enabled != 0,
                sandboxAvailable: raw.extras.sandbox_available != 0,
                sandboxStatusNote: MingaText.display(raw.extras.sandbox_status_note),
                sandboxTooltip: MingaText.display(raw.extras.sandbox_tooltip),
                extensionSource: raw.extras.extension_source,
                extensions: extensions,
                finishTasks: finishTasks
            )
        )
    }

    /// Whether this snapshot holds the very onboarding command `previous` holds, hidden or not.
    public func hasSameOnboarding(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_onboarding(handle, previous?.handle)
    }

    // MARK: Config state

    /// The last config state any frame sent, or `nil` before the first; a keyframe keeps it.
    public var configState: MingaConfigState? {
        var raw = CMingaMacosCore.MingaConfigState()
        guard minga_chrome_snapshot_config_state(handle, &raw) else { return nil }
        let options: [MingaConfigOption] = (0..<raw.option_count).compactMap { index in
            var option = CMingaMacosCore.MingaConfigOption()
            guard minga_chrome_snapshot_config_option(handle, index, &option),
                  let value = MingaConfigValue(option) else { return nil }
            return MingaConfigOption(name: MingaText.string(option.name), value: value)
        }
        let previews: [MingaThemePreview] = (0..<raw.theme_preview_count).compactMap { index in
            var preview = CMingaMacosCore.MingaThemePreview()
            guard minga_chrome_snapshot_config_theme_preview(handle, index, &preview) else { return nil }
            return MingaThemePreview(
                name: MingaText.display(preview.display_name), atom: MingaText.string(preview.atom),
                editorBg: preview.editor_bg, editorFg: preview.editor_fg, accent: preview.accent
            )
        }
        let keybindings: [MingaConfigKeybinding] = (0..<raw.keybinding_count).compactMap { index in
            var binding = CMingaMacosCore.MingaConfigKeybinding()
            guard minga_chrome_snapshot_config_keybinding(handle, index, &binding) else { return nil }
            return MingaConfigKeybinding(
                mode: MingaText.display(binding.mode), key: MingaText.display(binding.key),
                command: MingaText.display(binding.command), description: MingaText.display(binding.description)
            )
        }
        return MingaConfigState(options: options, themePreviews: previews, keybindings: keybindings)
    }

    /// Whether this snapshot holds the very config state `previous` holds.
    public func hasSameConfigState(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_config_state(handle, previous?.handle)
    }

    // MARK: Menu bar

    /// The last menu bar any frame sent, in the BEAM's order, or `nil` before the first; a keyframe keeps it.
    public var menuBar: [MingaMenuBarItem]? {
        var raw = CMingaMacosCore.MingaMenuBar()
        guard minga_chrome_snapshot_menu_bar(handle, &raw) else { return nil }
        return (0..<raw.item_count).compactMap { index in
            var item = CMingaMacosCore.MingaMenuBarItem()
            guard minga_chrome_snapshot_menu_bar_item(handle, index, &item) else { return nil }
            return MingaMenuBarItem(
                path: MingaText.string(item.path), label: MingaText.display(item.label), section: MingaText.display(item.section),
                kind: item.kind, command: MingaText.string(item.command), platformKey: MingaText.string(item.platform_key)
            )
        }
    }

    /// Whether this snapshot holds the very menu bar `previous` holds.
    public func hasSameMenuBar(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_menu_bar(handle, previous?.handle)
    }

    // MARK: Theme

    /// The committed theme, one colour per slot in ascending slot order, or `nil` before the first frame.
    public var theme: [MingaThemeColor]? {
        var raw = CMingaMacosCore.MingaTheme()
        guard minga_chrome_snapshot_theme(handle, &raw) else { return nil }
        return (0..<raw.slot_count).compactMap { index in
            var color = CMingaMacosCore.MingaThemeColor()
            guard minga_chrome_snapshot_theme_color(handle, index, &color) else { return nil }
            return MingaThemeColor(slot: color.slot, rgb: color.rgb)
        }
    }

    /// Whether this snapshot holds the very theme `previous` holds: a frame that sent a theme between them, even an unchanged one, makes them differ.
    public func hasSameTheme(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_theme(handle, previous?.handle)
    }
}

/// One notification card. `level` is the wire byte (0 info, 1 warning, 2 error, 3 success, 4 progress); `autoDismissMs` is `UInt32.max` for a card that stays.
public struct MingaNotificationCard: Sendable, Equatable {
    public let id: String
    public let level: UInt8
    public let flags: UInt8
    public let createdAt: UInt64
    public let updatedAt: UInt64
    public let autoDismissMs: UInt32
    public let title: String
    public let body: String
    public let source: String
    public let repeatCount: UInt16
    public let actions: [MingaNotificationCardAction]
}

/// One action on a notification card.
public struct MingaNotificationCardAction: Sendable, Equatable {
    public let id: String
    public let label: String
    public let key: String
}

/// The visible project home.
public struct MingaEmptyState: Sendable, Equatable {
    public let version: UInt8
    public let place: UInt8
    public let title: String
    public let path: String
    public let projectIcon: String
    public let gitBranch: String
    public let gitChangedCount: UInt32
    public let lastCommitAge: String
    public let folderNote: String
    public let needsYouCount: UInt16
    public let workingCount: UInt16
    public let reviewLabel: String
    public let reviewShortcut: String
    public let status: String
    public let note: String
    public let focusedID: String
    public let composerFocused: Bool
    public let composerText: String
    public let composerImageOffer: UInt64
    public let composerImages: [MingaHomeImage]
    public let composerTargetLabel: String
    public let composerIsScratch: Bool
    public let composerPlaceholder: String
    public let composerFocusHint: String
    public let modelLabel: String
    public let thinkingLabel: String
    public let providerStatus: UInt8
    public let installingLabel: String
    public let sections: [MingaEmptyStateSection]
}

/// An image in the committed Home draft, named by the BEAM.
public struct MingaHomeImage: Sendable, Equatable, Identifiable {
    public let id: UInt64
    public let name: String
}

/// One project home section; `sectionID` is the wire byte.
public struct MingaEmptyStateSection: Sendable, Equatable {
    public let sectionID: UInt8
    public let title: String
    public let empty: String
    public let activeCount: UInt16
    public let items: [MingaEmptyStateItem]
}

/// One project home row; `kind` is the wire byte and `iconColor` 0xRRGGBB.
public struct MingaEmptyStateItem: Sendable, Equatable {
    public let kind: UInt8
    public let id: String
    public let label: String
    public let detail: String
    public let meta: String
    public let jumpKey: String
    public let chord: String
    public let icon: String
    public let iconColor: UInt32
    public let iconKind: UInt8
    public let state: String
    public let stateCode: UInt8
    public let group: UInt8
    public let flags: UInt8
    public let needsYouCount: UInt16
    public let workingCount: UInt16
    public let branch: String
    public let changedCount: UInt32
    public let openFilesCount: UInt16
    public let gitStatus: String
    public let lineHint: String
    public let dirPath: String
    public let filename: String
    public let errorCount: UInt16
    public let recencyLabel: String
    public let targetLabel: String
    public let snippet: String
}

/// The window-level New project modal (`gui_new_project_modal`, 0xBD).
public struct MingaNewProjectModal: Sendable, Equatable {
    public let isExistingGit: Bool
    public let submitting: Bool
    public let canSubmit: Bool
    public let title: String
    public let pathText: String
    public let resolvedPath: String
    public let error: String
    public let statusText: String
    public let createHint: String
    public let submitLabel: String
    public let submitKey: String
    public let cancelLabel: String
    public let cancelKey: String
    public let steps: [String]
}

/// One step in `gui_onboarding` (0xBE).
public struct MingaOnboardingStep: Sendable, Equatable {
    public let id: String
    public let label: String
    public let subtitle: String
    public let completed: Bool
}

/// A key hint pill on an editing-model option card.
public struct MingaOnboardingKeyHint: Sendable, Equatable {
    public let key: String
    public let label: String
    public let tone: UInt8
}

/// An editing-model option card in Step 1 (`Keys`).
public struct MingaOnboardingEditingModelOption: Sendable, Equatable {
    public let id: UInt8
    public let title: String
    public let badge: String
    public let description: String
    public let selected: Bool
    public let hints: [MingaOnboardingKeyHint]
}

/// A live workflow preview row in Step 1 (`Keys`).
public struct MingaOnboardingPreviewRow: Sendable, Equatable {
    public let description: String
    public let key: String
}

/// A palette preview row in Step 1 (`Keys`).
public struct MingaOnboardingPaletteItem: Sendable, Equatable {
    public let label: String
    public let key: String
    public let muted: Bool
}

/// A theme card option in Step 2 (`Appearance`).
public struct MingaOnboardingThemeOption: Sendable, Equatable {
    public let id: String
    public let label: String
    public let description: String
    public let selected: Bool
}

/// A monospace font option in Step 2 (`Appearance`).
public struct MingaOnboardingFontOption: Sendable, Equatable {
    public let name: String
    public let bundled: Bool
    public let installed: Bool
    public let selected: Bool
}

/// A syntax-toned token inside a preview line.
public struct MingaOnboardingToken: Sendable, Equatable {
    public let text: String
    public let tone: UInt8
}

/// A line in the config preview or Step 2 sample code preview.
public struct MingaOnboardingConfigPreviewLine: Sendable, Equatable {
    public let lineNumber: UInt16
    public let isActiveStep: Bool
    public let twistKind: UInt8
    public let tokens: [MingaOnboardingToken]
}

/// Header fields of `gui_onboarding` (0xBE).
public struct MingaOnboardingHeader: Sendable, Equatable {
    public let headerSubtitle: String
    public let configPathDisplay: String
    public let saveError: String
    public let statusLabel: String
}

/// Step 1 (`Keys`) section fields of `gui_onboarding` (0xBE).
public struct MingaOnboardingKeysSection: Sendable, Equatable {
    public let editingModel: UInt8
    public let options: [MingaOnboardingEditingModelOption]
    public let previewTitle: String
    public let previewBadge: String
    public let previewRows: [MingaOnboardingPreviewRow]
    public let paletteTitle: String
    public let paletteCrumb: String
    public let paletteItems: [MingaOnboardingPaletteItem]
}

/// Step 2 (`Appearance`) section fields of `gui_onboarding` (0xBE).
public struct MingaOnboardingAppearanceSection: Sendable, Equatable {
    public let theme: String
    public let themeOptions: [MingaOnboardingThemeOption]
    public let fontFamily: String
    public let fontOptions: [MingaOnboardingFontOption]
    public let customFontSelected: Bool
    public let customFontText: String
    public let customFontFocused: Bool
    public let customFontStatus: UInt8
    public let customFontStatusText: String
    public let fontSize: UInt8
    public let fontLigatures: Bool
    public let fontZoomHint: String
    public let ligatureSample: String
    public let sampleLines: [MingaOnboardingConfigPreviewLine]
}

/// Footer and navigation chrome fields of `gui_onboarding` (0xBE).
public struct MingaOnboardingNav: Sendable, Equatable {
    public let canBack: Bool
    public let canNext: Bool
    public let nextLabel: String
    public let nextKey: String
    public let backLabel: String
    public let backKey: String
    public let skipLabel: String
    public let skipKey: String
    public let footerMoveKey: String
    public let footerMoveLabel: String
    public let footerNextKey: String
    public let footerNextLabel: String
}

/// One curated AI plugin row on Step 3 (`gui_onboarding`, 0xBE).
public struct MingaOnboardingAiPlugin: Sendable, Equatable {
    public let id: String
    public let name: String
    public let description: String
    public let cliName: String
    public let cliStatus: UInt8
    public let cliStatusText: String
    public let installGuidance: String
    public let selected: Bool
    public let restartHint: String
}

/// Apple Intelligence default-model state on Step 3 (`gui_onboarding`, 0xBE).
public struct MingaOnboardingAppleIntelligence: Sendable, Equatable {
    public let visible: Bool
    public let status: UInt8
    public let reason: String
    public let selected: Bool
    public let canToggle: Bool
    public let sourceLabel: String
    public let label: String
}

/// ChatGPT OAuth status on Step 3 (`gui_onboarding`, 0xBE).
public struct MingaOnboardingOAuthState: Sendable, Equatable {
    public let status: UInt8
    public let error: String
    public let statusLabel: String
    public let actionLabel: String
}

/// One Direct API key provider option on Step 3 (`gui_onboarding`, 0xBE).
public struct MingaOnboardingApiKeyProvider: Sendable, Equatable {
    public let id: String
    public let label: String
    public let placeholder: String
}

/// One BEAM-masked saved Direct API key chip on Step 3 (`gui_onboarding`, 0xBE).
public struct MingaOnboardingSavedApiKey: Sendable, Equatable {
    public let providerID: String
    public let providerLabel: String
    public let maskedValue: String
}

/// One discovered or manual model entry for the new company gateway draft (`gui_onboarding`, 0xBE).
public struct MingaOnboardingGatewayModel: Sendable, Equatable {
    public let id: String
    public let selected: Bool
    public let tools: Bool
    public let contextWindow: UInt32
    public let maxOutput: UInt32
}

/// Company gateway state and new-gateway draft (`gui_onboarding`, 0xBE).
public struct MingaOnboardingGateway: Sendable, Equatable {
    public let expanded: Bool
    public let hasExisting: Bool
    public let existingGuidance: String
    public let name: String
    public let baseURL: String
    public let hasToken: Bool
    public let verifyStatus: UInt8
    public let verifyError: String
    public let validationError: String
    public let discoveredModels: [MingaOnboardingGatewayModel]
    public let manualModels: [MingaOnboardingGatewayModel]
    public let canVerify: Bool
    public let hasDraft: Bool
}

/// Step 3 (AI and models) section of `gui_onboarding` (0xBE).
public struct MingaOnboardingAiSection: Sendable, Equatable {
    public let plugins: [MingaOnboardingAiPlugin]
    public let appleIntelligence: MingaOnboardingAppleIntelligence
    public let oauth: MingaOnboardingOAuthState
    public let apiKeyProviders: [MingaOnboardingApiKeyProvider]
    public let savedApiKeys: [MingaOnboardingSavedApiKey]
    public let gateway: MingaOnboardingGateway
    public let credentialsNote: String
    public let configPreviewFootnote: String
}

/// Shared Finish result carried in `gui_onboarding` (0xBE).
public struct MingaOnboardingFinishResult: Sendable, Equatable {
    public let phase: UInt8
    public let applyOutcome: UInt8
    public let statusText: String
    public let recoveryText: String
    public let restartSummary: String
    public let canRetry: Bool
    public let canOpenHome: Bool
    public let canContinueToHome: Bool
}

/// One MCP harness integration row on Step 4 (`gui_onboarding`, 0xBE).
public struct MingaOnboardingMcpHarness: Sendable, Equatable {
    public let id: String
    public let label: String
    public let detected: Bool
    public let selectable: Bool
    public let selected: Bool
    public let installHint: String
    public let result: UInt8
    public let resultDetail: String
}

/// One configured remote SSH host endpoint on Step 4 (`gui_onboarding`, 0xBE).
public struct MingaOnboardingRemoteHost: Sendable, Equatable {
    public let id: String
    public let display: String
    public let host: String
    public let user: String
    public let hasPort: Bool
    public let port: UInt16
}

/// Step 4 (`Integrations`) section of `gui_onboarding` (0xBE).
public struct MingaOnboardingIntegrationsSection: Sendable, Equatable {
    public let mcpMode: UInt8
    public let mcpSummary: String
    public let harnesses: [MingaOnboardingMcpHarness]
    public let remoteHosts: [MingaOnboardingRemoteHost]
    public let remoteDraft: String
    public let canAddRemote: Bool
    public let remoteError: String
}

/// One optional editor extension row on Step 5 (`gui_onboarding`, 0xBE).
public struct MingaOnboardingExtensionOption: Sendable, Equatable {
    public let id: String
    public let label: String
    public let recommended: Bool
    public let selected: Bool
    public let supportsHex: Bool
    public let supportedSourcesNote: String
}

/// One ordered `ON FINISH` checklist row on Step 5 (`gui_onboarding`, 0xBE).
public struct MingaOnboardingFinishTask: Sendable, Equatable {
    public let id: String
    public let label: String
    public let status: UInt8
    public let detail: String
}

/// Step 5 (`Extras`) section of `gui_onboarding` (0xBE).
public struct MingaOnboardingExtrasSection: Sendable, Equatable {
    public let installCli: Bool
    public let cliAlreadyInstalled: Bool
    public let cliStatusNote: String
    public let approvalMode: UInt8
    public let sandboxEnabled: Bool
    public let sandboxAvailable: Bool
    public let sandboxStatusNote: String
    public let sandboxTooltip: String
    public let extensionSource: UInt8
    public let extensions: [MingaOnboardingExtensionOption]
    public let finishTasks: [MingaOnboardingFinishTask]
}

/// The `Servus.` onboarding wizard (`gui_onboarding`, 0xBE).
public struct MingaOnboarding: Sendable, Equatable {
    public let stepIndex: UInt8
    public let steps: [MingaOnboardingStep]
    public let header: MingaOnboardingHeader
    public let keys: MingaOnboardingKeysSection
    public let appearance: MingaOnboardingAppearanceSection
    public let configPreviewLines: [MingaOnboardingConfigPreviewLine]
    public let nav: MingaOnboardingNav
    public let ai: MingaOnboardingAiSection
    public let finish: MingaOnboardingFinishResult
    public let integrations: MingaOnboardingIntegrationsSection
    public let extras: MingaOnboardingExtrasSection
}

/// The settings panel's state.
public struct MingaConfigState: Sendable, Equatable {
    /// In the BEAM's order; a name sent twice appears twice.
    public let options: [MingaConfigOption]
    public let themePreviews: [MingaThemePreview]
    public let keybindings: [MingaConfigKeybinding]
}

/// One option and its value.
public struct MingaConfigOption: Sendable, Equatable {
    public let name: String
    public let value: MingaConfigValue
}

/// An option's value, by its wire type.
public enum MingaConfigValue: Sendable, Equatable {
    case bool(Bool)
    case int(Int32)
    case string(String)
    case atom(String)
    case float(Double)

    /// The value the core held, or `nil` for a value type this build does not know, which the option is then left out for.
    init?(_ option: CMingaMacosCore.MingaConfigOption) {
        switch option.value_type {
        case 1: self = .bool(option.bool_value)
        case 2: self = .int(option.int_value)
        // A string value is shown in the settings panel; an atom value is matched against the shell's own names, such as a theme preview's atom.
        case 3: self = .string(MingaText.display(option.text))
        case 4: self = .atom(MingaText.string(option.text))
        case 5: self = .float(Double(bitPattern: option.float_bits))
        default:
            assertionFailure("config option value type \(option.value_type) is not one the core holds")
            return nil
        }
    }
}

/// One built-in theme preview; colours are 0xRRGGBB.
public struct MingaThemePreview: Sendable, Equatable {
    public let name: String
    public let atom: String
    public let editorBg: UInt32
    public let editorFg: UInt32
    public let accent: UInt32
}

/// One keybinding the settings panel lists.
public struct MingaConfigKeybinding: Sendable, Equatable {
    public let mode: String
    public let key: String
    public let command: String
    public let description: String
}

/// One menu bar item; `kind` is the wire byte (0 command, 1 group).
public struct MingaMenuBarItem: Sendable, Equatable {
    public let path: String
    public let label: String
    public let section: String
    public let kind: UInt8
    public let command: String
    public let platformKey: String
}

/// One theme slot and its colour, 0xRRGGBB.
public struct MingaThemeColor: Sendable, Equatable {
    public let slot: UInt8
    public let rgb: UInt32

    /// The slot as the shell applies it: id, red, green, blue.
    public var components: (slotId: UInt8, r: UInt8, g: UInt8, b: UInt8) {
        (slot, UInt8((rgb >> 16) & 0xFF), UInt8((rgb >> 8) & 0xFF), UInt8(rgb & 0xFF))
    }
}
