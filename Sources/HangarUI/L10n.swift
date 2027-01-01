import AgentStatus
import Exec
import Foundation
import GhosttyBridge
import Git
import Observation
import Workspace

/// Every UI string (decision HD-038): `Resources/<lang>.lproj/Localizable.strings`, keys = `Key` cases.
/// Reading a string inside a SwiftUI body observes `language`, so switching it redraws the UI live.
@MainActor public enum L10n {
    /// Observable holder of the chosen language (a static stored property can't be observed).
    @Observable final class Selection {
        var language: Language = .system
    }
    static let selection = Selection()

    /// The setting (`system` / `ru` / `en`); set from config at launch and from Settings.
    public static var language: Language {
        get { selection.language }
        set { selection.language = newValue }
    }

    /// `system` → ru if the first preferred language is Russian, else en.
    nonisolated static func resolve(_ language: Language, preferred: [String] = Locale.preferredLanguages) -> Language {
        language.resolved(preferred: preferred)
    }

    /// SwiftPM's generated `Bundle.module` fatalErrors when the bundle is missing, so it is never used: look in
    /// Contents/Resources (bundle.sh), next to the executable (`swift run`), and in DEBUG next to the test
    /// bundle in .build. Nothing found → strings fall back to their key names instead of crashing.
    nonisolated static let resources: Bundle? = {
        var dirs = [Bundle.main.resourceURL, Bundle.main.bundleURL]
        #if DEBUG
        dirs.append(Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent())
        #endif
        return findResources(in: dirs)
    }()
    private final class BundleMarker {}

    nonisolated static func findResources(in dirs: [URL?]) -> Bundle? {
        for case let dir? in dirs {
            if let bundle = Bundle(url: dir.appendingPathComponent("Hangar_HangarUI.bundle")) { return bundle }
        }
        return nil
    }

    nonisolated private static func lproj(_ lang: Language, in resources: Bundle?) -> Bundle? {
        resources?.url(forResource: lang.rawValue, withExtension: "lproj").flatMap(Bundle.init(url:))
    }

    nonisolated private static let lprojBundles: [Language: Bundle] = {
        var out: [Language: Bundle] = [:]
        for lang in [Language.ru, .en] { out[lang] = lproj(lang, in: resources) }
        return out
    }()

    /// Raw table of one language (tests check that ru and en have exactly the `Key` set).
    nonisolated static func table(_ lang: Language) -> [String: String]? {
        guard let url = lprojBundles[lang]?.url(forResource: "Localizable", withExtension: "strings") else { return nil }
        return NSDictionary(contentsOf: url) as? [String: String]
    }

    /// `key` in `lang` from `resources`; the key name when the bundle or the key is missing.
    nonisolated static func lookup(_ key: Key, _ lang: Language, in resources: Bundle?) -> String {
        let bundle = resources === Self.resources ? lprojBundles[lang] : lproj(lang, in: resources)
        return bundle?.localizedString(forKey: key.rawValue, value: key.rawValue, table: nil) ?? key.rawValue
    }

    static func s(_ key: Key) -> String { lookup(key, resolve(language), in: resources) }

    static func f(_ key: Key, _ args: CVarArg...) -> String {
        String(format: s(key), locale: Locale(identifier: resolve(language).rawValue), arguments: args)
    }

    nonisolated enum Key: String, CaseIterable, Sendable {
        case remoteFilesUpload, remoteFilesUploadButton, remoteFilesRefresh, remoteFilesEmpty, remoteFilesDropInto, remoteFilesUploading
        case remoteFilesUploaded, remoteFilesProgress, remoteFilesWaiting, remoteFilesExistsIn, remoteFilesForAll, remoteFilesSkip
        case remoteFilesReplace, remoteFilesMerge, remoteFilesCancel, remoteFilesDismiss, remoteFilesLogIn, remoteFilesUnknownFolder
        case remoteFilesNoAccess, remoteFilesMissing, remoteFilesFailed, uploadUnreadable, uploadOffline, uploadNoAccess
        case uploadKindClash, uploadNoTar, uploadIncomplete, uploadFailed, uploadNameTooLong
        case sectionPinned, sectionArchived, sectionSSHHosts, newTask, newTaskHelp
        case newChatsInCopy, newChatsInCopyNote, copyBeingMade, copyFetching, copyNotMade, copyInterrupted, copyGitRefused, copyGitFailed, copyNoBase, startInProjectFolder, inspectorNoCopyYet, copyNotMadeFor, copyBaseGone
        case copyFromKnown, copyFromKnownAt, copyBaseUnknown, fetchNoConnection, fetchSlow, fetchRefused, fetchUnknownHost, fetchNotDone
        case newTaskIn, newTaskSheet, newChatNoFolder, folderBusy, newChatInCopy, newChatInCopyHelp, addProject, addProjectEllipsis, restore, rename
        case pin, unpin, archive, folderMissing
        case statusWorking, statusWaiting, statusDone, statusFailed, statusIdle, statusLimit, limitUntil, rowWithStatus
        case statusDoneSeen, statusDoneNew, markUnread, rowWaitingMin, rowWaitingHour, waitingFor
        case folderMissingPath, more, settings, settingsHelp, settingsEllipsis
        case collapseSidebarHelp, expandSidebarHelp, inspectorHelp, diffUnavailable, newTabHelp, closeTabHelp, allTabsHelp
        case taskNamePlaceholder, escCancel, cancel, create, configNotApplied
        case usingDefaults, launchFailed, terminalCreateFailed, exited, exitedWithCode, relaunchHint, hostNotConnected, hostRefused, hostOffline, remoteNoGit, sessionDetached, conversationNotLinked, conversationLost, conversationLostUnknown, conversationLostUnreadable, conversationLostNotResumed, conversationNotResumed, conversationsUnreadable, conversationMoving, removalFolder, removalNoteFile, removalNoteText
        case emptyNoTask, emptyNoTabs, terminalTab, ghosttyFailed, retry, quit, menuHide
        case menuQuit, menuEdit, undo, redo, cut, copy
        case paste, selectAll, languageTitle, languageSystem, languageRu, languageEn
        case dropRight, dropLeft, dropUp, dropDown, paneNew, paneEditorCap, continueTitle, closePane, detachPane, paneAgentWorking, paneAgentWorkingInfo, tabAgentWorkingInfo, defaultAgent, defaultAgentHint, editor, externalEditor, externalEditorHint, externalEditorPlaceholder, updatesSection, inboxTitle, inboxEmpty, emptyNoProject
        case appearance, themeTitle, themeGraphite, saveFailed, integrationSaveFailed
        case settingsGeneral, settingsNotifications, settingsIntegrations, settingsAdvanced, configFile, showInFinder
        case pillInstalled, pillMissing, pillOutdated, pillUnavailable, pillChecking, pillError, sectionProjectTitle, sectionToolsTitle
        case notificationsTitle, limitNotificationsTitle, toggleOn, toggleOff, agentPermission, agentQuestion, agentDone, agentFailed, agentLimit
        case noticeOpen, noticeAllow, noticeReply, noticeOpenLimits, noticeRelaunch, agentExited, agentExitedCode
        case notifyPermissionTitle, notifyQuestionTitle, notifyDoneTitle, notifyFailedTitle, soundTitle, soundNone, soundDefault
        case allowFromNotificationTitle, allowFromNotificationHelp, notifyWhenActiveTitle, notifyWhenActiveHelp
        case notificationPermissionTitle, notificationsAllowedInSystem, notificationsNotAsked, notificationsDeniedInSystem, openSystemSettings
        case urgentNotice, muteSession, unmuteSession, projectNotificationsAll, projectNotificationsUrgent, projectNotificationsOff
        case projectNotificationsTitle, notifySegmentAll, notifySegmentUrgent, notifySegmentOff, mutedSessionHelp
        case revealInFinder, copyPath, openIn, openFailed, deletePermanently, deleteTaskConfirm, deleteTaskInfo, delete
        case linkNotFound, terminalLinkMissing, allWaiting, allWaitingClose, waitingElsewhere, waitingMore, nobodyWaiting, inbox, inboxRecentDone, inboxDismiss, inboxClear, cmdNextAttention
        case alsoDeleteWorktree, deleteAnyway, worktreeRemoveFailed, branchKept
        case projectSettingsEllipsis, projectSettings, removeFromHangar, removeProjectConfirm, removeProjectInfo, remove, splitRight, splitDown
        case drawerTitle, drawerToggle, drawerHelp
        case closeTab, projectName, projectPath, chooseEllipsis, defaultBranch, worktreeFolder, creatingWorktreeWait, worktreeRootInsideProject, worktreesInsideNotice, keepWorktreesBeside, keepWorktreesBesideHelp, pathMustBeAbsolute, branchAuto, save
        case ok, exitStatus, stateCorrupt, stateUnreadable, stateNewer, stateNewerInfo
        case clipboardRead, clipboardPasteUnsafe, allow
        case branchInvalid, branchExists, fetchFailed, createWithoutFetch, fetchCancelled, noCommits
        case branchDirty, branchDirtyHint, branchDirtyNewHint, branchCheckedOutInChat, branchInArchivedCopy, branchCheckedOutAt, branchIgnoredOverwrite, branchOperationInProgress
        case worktreeLabel, newBranch, refreshHelp
        case whereToWork, whereFolder, whereFolderBranch, whereFolderCommit, whereFolderShared, whereCopy, whereCopyHint
        case copyNeedsCommit, branchFrom, taskFor, taskLater, chatNumbered, createHelp
        case actionNeedsName, actionNeedsCommand, worktreeFolderNote, worktreeCopyNote, setupCommandNote, setupCommandPlaceholder, createWaitsRepo, createNeedsBase, taskPromptPlaceholder, hostInvalid, remotePathPlaceholder, installCancelLocked, noticeSend, subChatNeedsTask
        case searchBranches, branchesRemote, branchesLocal, branchDefault, branchTask
        case switcherSearch, switcherLocal, switcherRemote, branchCurrent, branchInChatNote, branchInFolderNote, branchNewFrom, branchCopyName, branchCreate, branchCreateNamed
        case branchNamePrompt, branchFromCurrent, branchSwitching, branchCreating, branchesLoading, branchSwitchHint
        case branchDirtyRepo, branchSwitched, branchCreated
        case updatedAgo, justNow, minutesAgo, hoursAgo, daysAgo
        case quitWork, quitWorkStops, quitAgents, quitSubagents, quitCommands, quitProcesses, quitScheduled, agentsWorkingInfo
        case keepAwakeTitle
        case keepAwakeOffHelp, keepAwakeActiveHelp, keepAwakeGraceHelp, keepAwakeScreenHelp, keepScreenOn, cmdKeepScreenOn
        case limitSession, limitSessionShort, limitWeekShort, limitNoData, limitWeekAll, limitWeek, limitWeekModel, resetIn, durationMin, durationHourMin, durationDayHour, durationUnderMin, durationHour
        case limitAlmost, limitReached, limitBadgeAlmost, limitBadgeFull, limitsShortcutHint, refresh, limitsHelp
        case integrationClaude, integrationCodex, integrationInstalled, integrationStatuslineByUser, integrationOutdated
        case hooksMissing, codexNotifyMissing, installEllipsis, updateEllipsis, removeIntegration, codexNotFound, codexLookup
        case integrationNeedsApp, settingsInvalidJSON, settingsUnsupported, fileChanged, codexConfigUnsupported, integrationWriteFailed
        case integrationConfirmTitle, backupWillBeCreated, backupCreated, linesUnchanged, apply, moveToApplications, integrationChecking
        case integrationMCP, copyCommand, commandCopied, mcpHint, dockBadgeTitle, dockBadgeHelp
        case fileCountOne, fileCountFew, fileCountMany, statusShowChanges
        case segmentFiles, segmentChanges, segmentChangesTitle, changesWholeBranch, changesHintToBase, changesHintUncommitted, changesHintToUncommitted
        case openInEditorTab, copyRelativePath, taskArchived, undoArchive, keepAwakeShort
        case chatsArchivedMany, undoIncomplete, chatBack, removeProjectCopies, archiveRiskTitle, deleteRiskTitle, archiveChanged, riskUnsaved, riskAgent, riskGoesLater, riskGoesLaterIn, riskGoesNow, riskMore, riskUncommitted, riskIgnored
        case riskHidden, riskSubmodules, riskUnchecked, riskNested, riskOperation, riskSaved, riskLocked, riskLockedNoReason
        case archiveAnyway, archiveFailed, restoreFailed, restoreOtherRepo, restoreOtherRepoInfo, restoreOtherRepoHere, restoreNoProject, restoreNoProjectInfo, restoreHeldDetached, restoreHeldByRemovalDetached, restoreHeld, restoreHeldInfo, restoreHeldByRemoval, restoredTooLate, restoredTooLateInfo, orphanKept, branchGone, branchGoneInfo, restoreWithoutWorktree
        case keepAwakeHint, limitNotificationsHelp, dockBadgeHelpQuiet, intCodexLater
        case terminalFont, terminalFontHint, terminalFontNoFile, openFile
        case riskProgram, programRunning, programUnknown, programUnknownInfo, tabProgramInfo, paneProgramInfo, programsQuit, programsQuitInfo
        case baseMissing, baseMissingUnknown, noChanges, statusTruncated, filesTruncated, gitFailed
        case inspectorWorktreeMoved, inspectorWorktreeMissing, worktreeMovedTo, copyFollowed, worktreeNotFound, removingCopy, removeCopyFailed, copyKept, keptNotACopy, keptNoMark, keptForgotten, restoreFolderLost, keptDeclined, keptHalfMade, restoredLeaving, restoredLeavingInfo, keptChanged, keptChangedFile, keptRestoreFailed, relinkWorktree, relinkWorktreeHelp, notGitNoCopies, preparingConversation
        case agentInCopy, agentInCopyDetached, adoptCopy, adoptCopyHelp, adoptCopyDetached, hideAgentBar, worktreesNotIgnoredNotice, excludeWillAdd, hideFromGitButtonLong
        case diffBinary, diffImageBefore, diffImageAfter, diffTooLarge, diffModeChange, diffRenamedFrom, diffNotChanged, diffNotAFile, diffTabHelp, diffNoChanges, diffChangeCounter, diffPrevChange, diffNextChange
        case terminalFindPlaceholder, terminalFindCounter, terminalFindNone, terminalFindUp, terminalFindDown, terminalFindClose
        case diffViewed, diffMarkViewed, diffUnmarkViewed, changesViewed, changesViewedOf, diffPreview, diffPreviewHelp, diffPreviewFailed, renderCode
        case hostPausedBar, integrationNotInstalled, integrationShortInstalled, integrationShortOutdated, removeEllipsis, addLocalProject, addRemoteProject, hostConnected, hostConnecting, hostReconnecting, hostUnreachable, hostDisconnected, hostPaused
        case reconnect, checkServer, disconnect, remoteProjectTitle, hostLabel, pathLabel, hostPlaceholder, connect
        case add, remotePathMissing, serverTitle, toolFound, toolMissing, toolOptional, toolOutdated, socketClient
        case installPlanTitle, install, installManual, allInstalled, sudoHint, noStatusClient, forwardFailed, forwardLate, serverHooksMissing, sshAuthFailed, sshLoginTimedOut
        case remoteIntegration, unsupportedShell, installFailed, close, hostGaveUp, integrationNeedsRemote, folderEmpty, noGitFiles, optionalToolsLabel
        case archiveToggleHelp, showFiles, hostsMenuHelp, refreshLimitsHelp, claudeLimitsHint, claudeLimitsHintHelp, codexLimitsFailed
        case worktreeRootHint, worktreeCopy, worktreeCopyHelp, setupCommand, setupCommandHelp, setupCommandSuggested, afterCreate, afterCreateSuggestedHelp, copyingEntry, copyFailed
        case connectToHost, connectHostTitle, openTerminal, closeTerminal, hostTerminal, plainSSHHint
        case pageTitle, pageBack, pageReload, pageOpenInBrowser, pagePreviewHelp, pageUnreachable, pageWaiting, pageExternal, pageDownload, pageCrashed
        case editorLargeReadOnly, editorTooLarge, editorBinary, editorMediaUnplayable, editorDocumentUnshowable, editorOpenInApp, editorSpecialFile, editorMissing, editorReadFailed, editorSaveFailed
        case editorConflict, editorGone, editorReload, editorKeepMine, editorUnsavedTitle, editorUnsavedInfo, editorDontSave
        case diffInline, diffSideBySide, editorMinimap, editorUnsavedQuit, sheetOpenQuit, sheetOpenQuitInfo
        case diffWrap, diffNewFile, diffDeletedFile, diffOneSide, diffInlineNarrow, diffNarrow
        case revertFile, revertTitle, revertInfoCounts, revertInfoEdits, revertInfoNew, revertInfoDeleted, revertInfoRenamed, revertButton, revertDone, revertUndo, revertRemote, revertUnsavedTitle, revertUnsavedInfo, revertFailed, revertUndoFailed, revertNotAFile, revertNothing, revertDiffHelp, revertUndoChanged, revertSnapshotKept, revertChangedMeanwhile
        case explorerNewFile, explorerNewFolder, explorerCollapseAll, explorerTerminal, explorerDuplicate, explorerDelete, explorerItemsOne
        case explorerItemsFew, explorerItemsMany, explorerDeleteTitle, explorerDeleteManyTitle, explorerDeleteInfo, explorerDeleteUnsaved, explorerDeleteButton
        case explorerDeleted, explorerReplaceTitle, explorerReplaceManyTitle, explorerReplaceInfo, explorerReplaceButton, explorerDiffUnsaved, explorerHidden
        case explorerErrEmpty, explorerErrName, explorerErrOutside, explorerErrProtected, explorerErrMissing, explorerErrNotFolder, explorerErrExists
        case explorerErrSameNames, explorerErrIntoItself, explorerErrContains, explorerErrChanged, explorerErrStillInTrash, explorerErrSystem
        case editorMenuDefinition, editorMenuReferences, editorMenuRename, editorMenuFormat, editorMenuComment
        case editorMenuCut, editorMenuCopy, editorMenuPaste, editorMenuSendLines, sendPathToChat, sendToChatNoAgent, sendToChatRefused, sendToChatRefusedInfo
        case edCustom, edAsTheme, edHintTheme, edHintCustom, edHintCustomSame, edResetAll, edColors, edSyntax, edCreated, edAllReset, edReplaceTitle, edReplaceInfo, edReplace, edReset, edResetTo, edThemeColors, edSystemPalette, edHue, edLightness, edOpacity, edFontSection, edIndentSection, edViewSection, edFont, edSize, edLineHeight, edLigatures, edTabSize, edDetect, edWrap, edLineHighlight, edCursor, edBlink, edWhitespace, edBracketColors, edBracketGuides, edIndentGuides, edFormatOnSave, edSystemFont, edPt, edLineAuto, edAuto, edSmaller, edLarger, edWrapOff, edWrapOn, edLhNone, edLhGutter, edLhLine, edLhAll, edCursorLine, edCursorBlock, edCursorUnderline, edBlinkBlink, edBlinkSmooth, edBlinkSolid, edWsNone, edWsSelection, edWsAll, edGuidesNone, edGuidesActive, edGuidesAll, edDetectTip, edFormatTip, edLineHeightTip, edLigaturesTip, edcKeyword, edcControl, edcString, edcEscape, edcRegexp, edcComment, edcNumber, edcType, edcFunction, edcVariable, edcConstant, edcJsonKey, edcPunctuation, edcOperator, edcText, edcBackground, edcLine, edcSelection, edcFind, edcGutter, edcGutterActive, edcCursor, edcIndent, edcIndentActive, edcWhitespace, edcBrackets, edcBracket1, edcBracket2, edcBracket3, edcDiffAddedLine, edcDiffRemovedLine, edcDiffAddedText, edcDiffRemovedText, edsKeyword, edsControl, edsString, edsEscape, edsComment, edsNumber, edsType, edsFunction, edsVariable, edsConstant, edsJsonKey, edsPunctuation, edsOperator, edsText
        case editorRenameOtherFiles, editorRenameRefused, editorRainbowTitle, editorTodoTitle, editorDependencyReadOnly, tsReady, tsLoading, tsStopped, tsNoTypeScript, tsNoNode, tsNotConnected, tsTooltip, tsUnavailableTip, lspLoading, lspStopped, lspMissing, lspMissingTip, lspTooltip, lspSection, lspInstalledFrom, lspNotInstalled, lspFromProject, lspSourceProject, lspTsDetail, lspNeedsXcode, lspXcodeTip, lspNeedsNode, lspNeedsGo, lspDownload, lspDownloadTip, lspRemove, lspRetry, lspDownloading, lspInstalling, lspToolFailed, lspNoAsset, lspDownloadFailed, lspNotOwned, lspNoExecutable, lspNotExecutable, downloadTooLarge
        case paletteSearch, paletteTasks, paletteFiles, paletteCommands, paletteEmpty, paletteLoading, paletteNoCommand, paletteNoFolder, palettePathNoSession, palettePathRemote, paletteModeQuick, paletteModeCommands, paletteModePath, paletteHintQuick, paletteHintCommands, paletteHintPath, cmdQuickOpen, cmdCommandPalette
        case cmdArchiveTask, cmdPrevTask, cmdNextTask, cmdPrevTab, cmdNextTab, cmdToggleSidebar, cmdToggleInspector, cmdChatOnly
        case cmdNewTab, cmdCloseTab, cmdShowFiles, cmdShowChanges, cmdLimits
        case thisMac, notifySectionEvents, notifySectionSystem, cmdNextWorking
        case updateTo, updateAvailableHelp, updateSheetTitle, updateCurrent, updateNoNotes, updateInstall, updateRestart
        case updateLater, updateSkip, updateDownloading, updateDownloadingPlain, updatePreparing, updateReady, updateQuitHint
        case updateManual, updateFailed, updateInstallFailed, updateChecksumMismatch, updateWrongApp, updateOpenPage
        case checkUpdatesTitle, versionTitle, checkNow, updateChecking, updateUpToDate, updateCheckFailed, updateDevBuild
        case updateOtherInstance, updateUntrusted, updateBadSignature
        case chatDeleted, chatDeletedWithConversations, deletionInterrupted, checkAgain, oneConversation, conversationCountOne, conversationCountFew, conversationCountMany, moreCount, deleteConversations, deleteConversationsSize, deleteResumed, deleteResumedSize, deleteOthers, deleteOthersSize, deleteFreesSpace, deleteCloseOthers, deleteConversationsStay, deleteMemoryStays, deletePartial, deleteSharedCopy, deleteStays, deleteChanged, deletingCopy, movingConversations, checkingConversations, askingClaude, deleteRefused, deleteCopyWaits, deleteCopyKept, deleteFailed, deleteAllBack, deleteSomeLeft, deleteCopyGone, failChanged, failPermission, failFile, failState, failTrash, failTaken, stayOtherChat, stayRecent, stayRecentFull, stayUsedSince, stayRunning, stayRunningFull, stayUnknown, stayUnknownFull, stayCopying, stayCopyingFull, stayLink, stayUnreadable, stayUnchecked, stayNotFound, stayLooked, stayLookedFull, stayOddId, stayOddIdFull, stayCodex, stayServer, stayFolderUnknown, stayFolderUnknownFull, stayNotAllowed
        case deleteCopyAway, deleteCopyKeptAway, cleanupShortOne, cleanupShortUpToOne, cleanupShortUpTo, cleanupShortMinuteOne, cleanupShortMinuteUpToOne, cleanupShortMinuteUpTo, cleanupTitle, cleanupPeriodNever, cleanupPeriodDays, cleanupOffHint, cleanupOnHint, cleanupNotOn, cleanupTurnOnAsk, cleanupTurnOn, cleanupConversations, cleanupConversationsHint, cleanupAsk, cleanupCounting, cleanupNowNone, cleanupNowOne, cleanupNowUpToOne, cleanupNowUpTo, cleanupMove, cleanupMoveSize, cleanupOld, cleanupNever, cleanupWarnsFirst, cleanupAfterOne, cleanupAfterUpToOne, cleanupAfterUpTo, cleanupMinuteOne, cleanupMinuteUpToOne, cleanupMinuteUpTo, cleanupShow, cleanupKeep, cleanupKeepNote, cleanupHide, cleanupMovesNote, cleanupDoneOne, cleanupDoneFew, cleanupDoneMany, cleanupNotDone, cleanupStayed, cleanupBranchLeft, cleanupConversationsLeft, cleanupStayOpen, cleanupStayEarly, cleanupStayPinned, cleanupStayKept, cleanupStayResting, cleanupStayServer, cleanupStayCodex, cleanupStayShared, cleanupStayBusy, cleanupStayCopy, cleanupStayCopyWaits, cleanupStayFamily, cleanupStayInUse, cleanupStayUnanswered, cleanupStayUnclear, cleanupStayFailed, deleteSubChatsOne, deleteSubChatsFew, deleteSubChatsMany
        case agentCountOne, agentCountFew, agentCountMany, subagentCountOne, subagentCountFew, subagentCountMany
        case subagentsWorkingOne, subagentsWorkingFew, subagentsWorkingMany
        case statusUnknown, unknownNoConnection, unknownWasLost, unknownRelaunched, unknownNoAnswer, unknownDeaf, unknownLast, inboxNoConnection, inboxWasLost
        case lastWorking, lastPermission, lastQuestion, lastDone, lastFailed, lastLimit, lastIdle
        case subagentsBehindOne, subagentsBehindFew, subagentsBehindMany
        case backgroundLine, backgroundCommandOne, backgroundCommandFew, backgroundCommandMany
        case backgroundProcessOne, backgroundProcessFew, backgroundProcessMany, backgroundScheduled
        case subagentProgress, subagentRemove, subagentRemoveAll, subagentRemoveHelp
        case tabCountOne, tabCountFew, tabCountMany, noAgents, rowWaiting, sessionsViewHelp
        case segmentGit, showGit, worktreeTag, chatCopyFolder, gitBranch, gitBranches, gitLocal, gitRemote, gitFetchHelp, gitSearch, gitAllBranches, gitAuthor, gitAllAuthors
        case gitFindAuthor, gitDate, gitAnyDate, gitToday, gitWeek, gitMonth, gitPath, gitPathPlaceholder, gitAnyPath, gitCommit
        case gitCommits, gitCopyHash, gitParents, gitNoCommits, gitNothingFound, gitYesterday, gitTodayAt, gitYesterdayAt
        case gitResizeHelp, gitAheadBehind, gitClearFilter, gitFound, gitFoundMore, opensMenu
        case sessionsNoMatch, sessionsTitle, sessionsYesterday, sessionsSearch, sessionsAll, sessionsGo, sessionsMarkerOpen
        case sessionsMessages, sessionsLoading, sessionsOffline, sessionsUntitled, sessionsTabOne, sessionsTabFew, sessionsTabMany
        case sessionsMore, sessionsMarkerArchived, sessionsChipOpen, sessionsChipArchived, sessionsChipHistory
        case sessionsReset, sessionsResetFilters, sessionsShowMore, sessionsReadingHost, sessionsHostTimedOut, sessionsHostFailed
        case sessionsOfflineHint, sessionsConnect, sessionsEmpty, sessionsNoMatchQuery, sessionsHelpSession, sessionsArchivedHelp
        case sessionsArchivedSince, sessionsContinueIn, sessionsContinueNew, sessionsRestoreHelp, sessionsProjectChip, sessionsProjectChipHelp
        case sessionsLoadFailedLocal, projectSessions, sessionsContinue, sessionsTimedOut, sessionsUnknownError
        case segmentSearch, cmdFindInFiles, searchPlaceholder, searchInclude, searchExclude, searchFilters, searchFiltersOn, searchCase, searchRegex, searchWord
        case searchClear, searchRunning, searchNothing, searchFailed, searchTruncated, searchFileTruncated
        case searchSkippedOne, searchSkippedFew, searchSkippedMany
        case searchMatchOne, searchMatchFew, searchMatchMany, searchInFilesOne, searchInFilesFew, searchInFilesMany
        case statuslineTitle, statuslineShow, statuslineHangar, statuslineUser, statuslineHangarHelp, statuslineUserHelp, statuslineNoOwnHelp
        case statuslinePreview, statuslineUserPreview, statuslineParts, statuslineNeedsIntegration, statuslineChipHelp, statuslineMoveLeft, statuslineMoveRight
        case statuslineSegModel, statuslineSegContext, statuslineSegFiveHour, statuslineSegWeek, statuslineSegBranch, statuslineSegEffort
        case statuslineProjects, statuslineProjectsHelp, statuslineOverridden, statuslineNotIgnored, statuslineFailed, fileReadOnly
        // Integrations by function (HD-111)
        case intOtherCopy, intForeignChanged, intRemoteMissing, intHooksTitle, intHooksClaudeSub, intHooksClaudeHelp, intHooksCodexSub, intLimitsTitle, intLimitsSub, intStatuslineTitle, intStatuslineSub, intStatuslineSheetTitle, intStatuslineSheetSub, intMCPSub, intMCPSheetSub, intThisMacTag, intThisMacTagHelp, intWhereInstalled, intWhereTo, intThisMac, intOffline, intOnConnect, intConnectEllipsis, intNoAgentOnHost, intSkipped, intFailed, intTipUpdated, intTipCurrent, intTipBackup, intTipOffline, intTipUndecided, intTipSkipped, intTipFailed, intTipNoAgent, intNotFound, intAgentNotFound, intMCPForeign, intMCPOtherCopy, intMCPFailed, intMCPUnreadable, intMCPMissing, intSheetTitle, intSheetSubtitle, intWhatChanges, intHideChanges, intNoChanges, intNotNow, intConnect, intHostTitle, intHostSubtitle, intHostSkip, intHostRemote, intPartHooks, intPartLimits, intPartStatusline, intNothingOn, intAgentOffHelp, intMCPNote, intSkillTitle, intSkillSub, intSkillForeign, intSkillHelp, awaitingIntegrationAnswer
        // Chats without a project
        case sectionChats, newFreeChat, allFreeChats, noProject, removeFromList, removeFreeChatConfirm, removeFreeChatInfo
        case freeChatsScope, freeChatsSearch, freeChatsEmpty, today, freeTimeNow, freeTimeMinutes, freeTimeHours, removeFreeChatButton
        case subChatsOne, subChatsFew, subChatsMany, subChatsWorking, subChatsWaitingOne, subChatsWaitingFew, subChatsWaitingMany, subChatLimit, subChatError, subChatsShow, subChatsHide
        // A chat's row (HD-204).
        case rowAsksPermission, rowAsks, rowFailed, rowLimit, rowLimitUntil, rowLimitWas, rowWorking, rowDone
        case rowInterrupted, rowSetupFailed, rowErrorUnknown, rowUnknown, rowUnknownWorked, rowUnknownPermission, rowUnknownQuestion
        case rowUnknownRelaunched, rowUnknownSilent, rowUnknownNoConnection, rowUnknownDeaf, stepEdit, stepEditAny, stepRead, stepReadAny, stepCommand, stepCommandAny
        case stepSearch, stepWeb, agentErrorServer, agentErrorLogin, agentErrorOrg, agentErrorHold, agentErrorBilling, agentErrorRequest
        case agentErrorModel, agentErrorTokens, agentErrorCloud, archiveRow, archiveAll, archiveReturn, archiveReturning, waitingHere, archiveShow, archiveHide
        case subagentsShow, subagentsHide, subagentRunning, subagentDone, subagentFailed, subagentUnderMinute, subagentMinutes
        case subagentHours, subagentPrompt, subagentReport, subagentRemoteNote, subagentPendingNote, subagentUnavailableNote, subagentRow
        case subagentPanelTitle, subagentPanelClose
        case subChatDone, newSubChat, newSubChatTitle, subChatTask, subChatTaskPlaceholder, subChatAgent, subChatWhereSame, subChatHint, subChatStart, subChatFailed
        case subChatWhereSameHint, newTaskProjectHelp, remoteFoldersHelp, remoteFoldersNeedConnect, remoteFoldersNone, remoteFoldersFailed
        case existingBranchesHelp, existingBranch, existingLocalBranch, existingBranchTracksHelp
        case actionNotRunning, actionRunHint, actionFinished, actionStopped, actionRun, actionsMenuHelp, actionStop, actionsEdit, actionRunningNote, actionPalette, cmdRunAction, actionConfirmTitle, actionConfirmInfo, actionConfirmButton, sectionActions, actionName, actionCommand, actionRestart, actionRestartHelp, actionRemove, actionAdd, actionFromRepo, actionFromRepoHelp, actionsHint, actionIncomplete, actionDuplicate, actionNotStarted, actionFolderMissing, actionFolder, actionFolderPlaceholder, actionFolderHelp, actionFolderInvalid, actionMoveUp, actionMoveDown, actionEditOwn, actionHide, actionShow, actionHiddenNote, actionBlank, actionSearch, actionDiscovering, actionNoSuggestions, actionRootGroup, actionRowMenu
        case menuChat, menuTab, menuView, menuWindow, menuHelp, menuMinimize, menuZoom, menuFullScreen, menuBringAllToFront, menuGoToTab, menuTabNumber, menuFocusPane, paneLeft, paneRight, paneAbove, paneBelow, cmdShortcuts, shortcutsSearch, shortcutsNothing, shortcutsTabs, shortcutsDone
        case chatsTabHelp, serversTabHelp, freeChatsHint, emptyServers, closeProjectTab, closeProjectTabHelp, allProjects, projectsUnseen, findProject
        case projectsUrgent, projectsRest, projectsClosed, projectIsOpen, cmdPrevProject, cmdNextProject, menuGoToProject, menuProjectNumber, shortcutsProjects
    }


    // Integrations by function (HD-111)
    static var intOtherCopy: String { s(.intOtherCopy) }
    static var intForeignChanged: String { s(.intForeignChanged) }
    static var intRemoteMissing: String { s(.intRemoteMissing) }
    static var intHooksTitle: String { s(.intHooksTitle) }
    static var intHooksClaudeSub: String { s(.intHooksClaudeSub) }
    static var intHooksClaudeHelp: String { s(.intHooksClaudeHelp) }
    static var intHooksCodexSub: String { s(.intHooksCodexSub) }
    static var intLimitsTitle: String { s(.intLimitsTitle) }
    static var intLimitsSub: String { s(.intLimitsSub) }
    static var intStatuslineTitle: String { s(.intStatuslineTitle) }
    static var intStatuslineSub: String { s(.intStatuslineSub) }
    static var intStatuslineSheetTitle: String { s(.intStatuslineSheetTitle) }
    static var intStatuslineSheetSub: String { s(.intStatuslineSheetSub) }
    static var intMCPSub: String { s(.intMCPSub) }
    static var intMCPSheetSub: String { s(.intMCPSheetSub) }
    static var intThisMacTag: String { s(.intThisMacTag) }
    static var intThisMacTagHelp: String { s(.intThisMacTagHelp) }
    static var intWhereInstalled: String { s(.intWhereInstalled) }
    static var intWhereTo: String { s(.intWhereTo) }
    static var intThisMac: String { s(.intThisMac) }
    static var intOffline: String { s(.intOffline) }
    static var intOnConnect: String { s(.intOnConnect) }
    static var intConnectEllipsis: String { s(.intConnectEllipsis) }
    static func intNoAgentOnHost(_ a: String) -> String { f(.intNoAgentOnHost, a) }
    static var intSkipped: String { s(.intSkipped) }
    static var intFailed: String { s(.intFailed) }
    static func intTipUpdated(_ a: String) -> String { f(.intTipUpdated, a) }
    static var intTipCurrent: String { s(.intTipCurrent) }
    static func intTipBackup(_ a: String) -> String { f(.intTipBackup, a) }
    static var intTipOffline: String { s(.intTipOffline) }
    static var intTipUndecided: String { s(.intTipUndecided) }
    static var intTipSkipped: String { s(.intTipSkipped) }
    static func intTipFailed(_ a: String) -> String { f(.intTipFailed, a) }
    static func intTipNoAgent(_ a: String) -> String { f(.intTipNoAgent, a) }
    static var intNotFound: String { s(.intNotFound) }
    static func intAgentNotFound(_ a: String, _ b: String) -> String { f(.intAgentNotFound, a, b) }
    static var intMCPForeign: String { s(.intMCPForeign) }
    static var intMCPOtherCopy: String { s(.intMCPOtherCopy) }
    static func intMCPFailed(_ a: String) -> String { f(.intMCPFailed, a) }
    static var intMCPUnreadable: String { s(.intMCPUnreadable) }
    static var intMCPMissing: String { s(.intMCPMissing) }
    static func intSheetTitle(_ a: String) -> String { f(.intSheetTitle, a) }
    static var intSheetSubtitle: String { s(.intSheetSubtitle) }
    static var intWhatChanges: String { s(.intWhatChanges) }
    static var intHideChanges: String { s(.intHideChanges) }
    static var intNoChanges: String { s(.intNoChanges) }
    static var intNotNow: String { s(.intNotNow) }
    static var intConnect: String { s(.intConnect) }
    static func intHostTitle(_ a: String) -> String { f(.intHostTitle, a) }
    static var intHostSubtitle: String { s(.intHostSubtitle) }
    static var intHostSkip: String { s(.intHostSkip) }
    static var intHostRemote: String { s(.intHostRemote) }
    static var intPartHooks: String { s(.intPartHooks) }
    static var intPartLimits: String { s(.intPartLimits) }
    static var intPartStatusline: String { s(.intPartStatusline) }
    static var intNothingOn: String { s(.intNothingOn) }
    static var intAgentOffHelp: String { s(.intAgentOffHelp) }
    static var intMCPNote: String { s(.intMCPNote) }
    static var intSkillTitle: String { s(.intSkillTitle) }
    static var intSkillSub: String { s(.intSkillSub) }
    static var intSkillForeign: String { s(.intSkillForeign) }
    static func intSkillHelp(_ a: String) -> String { f(.intSkillHelp, a) }
    static var awaitingIntegrationAnswer: String { s(.awaitingIntegrationAnswer) }

    // Search tab (find in files, HD-091)
    static var segmentSearch: String { s(.segmentSearch) }
    static var findInFiles: String { s(.cmdFindInFiles) }
    static var searchPlaceholder: String { s(.searchPlaceholder) }
    static var searchInclude: String { s(.searchInclude) }
    static var searchExclude: String { s(.searchExclude) }
    static var searchFilters: String { s(.searchFilters) }
    static var searchFiltersOn: String { s(.searchFiltersOn) }
    static var searchCase: String { s(.searchCase) }
    static var searchRegex: String { s(.searchRegex) }
    static var searchWord: String { s(.searchWord) }
    static var searchClear: String { s(.searchClear) }
    static var searchRunning: String { s(.searchRunning) }
    static var searchNothing: String { s(.searchNothing) }
    static func searchFailed(_ error: String) -> String { f(.searchFailed, error) }
    static func searchTruncated(_ n: Int) -> String { f(.searchTruncated, Int32(clamping: n)) }
    static func searchFileTruncated(_ n: Int) -> String { f(.searchFileTruncated, Int32(clamping: n)) }
    /// «12 совпадений в 3 файлах».
    /// Lines over 1 MiB the search dropped (minified files).
    static func searchSkipped(_ n: Int) -> String { count(n, .searchSkippedOne, .searchSkippedFew, .searchSkippedMany) }
    static func searchSummary(matches: Int, files: Int) -> String {
        count(matches, .searchMatchOne, .searchMatchFew, .searchMatchMany) + " " + count(files, .searchInFilesOne, .searchInFilesFew, .searchInFilesMany)
    }

    // «Сессии» (⌘Y)
    static var sessionsTitle: String { s(.sessionsTitle) }
    static var sessionsYesterday: String { s(.sessionsYesterday) }
    static var sessionsSearch: String { s(.sessionsSearch) }
    static var sessionsAll: String { s(.sessionsAll) }
    static var sessionsMore: String { s(.sessionsMore) }
    static var sessionsGo: String { s(.sessionsGo) }
    static var sessionsMarkerOpen: String { s(.sessionsMarkerOpen) }
    static var sessionsMarkerArchived: String { s(.sessionsMarkerArchived) }
    static var sessionsChipOpen: String { s(.sessionsChipOpen) }
    static var sessionsChipArchived: String { s(.sessionsChipArchived) }
    static var sessionsChipHistory: String { s(.sessionsChipHistory) }
    static var sessionsReset: String { s(.sessionsReset) }
    /// «Проект: shop».
    static func sessionsProjectChip(_ name: String) -> String { f(.sessionsProjectChip, name) }
    static var sessionsProjectChipHelp: String { s(.sessionsProjectChipHelp) }
    static var sessionsResetFilters: String { s(.sessionsResetFilters) }
    static func sessionsShowMore(_ n: Int) -> String { f(.sessionsShowMore, Int32(clamping: n)) }
    static func sessionsMessages(_ n: Int) -> String { f(.sessionsMessages, Int32(clamping: n)) }
    static var sessionsNoMatch: String { s(.sessionsNoMatch) }
    /// «По запросу «stripe» ничего нет».
    static func sessionsNoMatchQuery(_ query: String) -> String { f(.sessionsNoMatchQuery, query) }
    static var sessionsEmpty: String { s(.sessionsEmpty) }
    static var sessionsLoading: String { s(.sessionsLoading) }
    static func sessionsReadingHost(_ host: String) -> String { f(.sessionsReadingHost, host) }
    /// «devbox не ответил за 20 с».
    static func sessionsHostTimedOut(_ host: String, _ seconds: Int) -> String { f(.sessionsHostTimedOut, host, Int32(clamping: seconds)) }
    static func sessionsHostFailed(_ host: String) -> String { f(.sessionsHostFailed, host) }
    static func sessionsOffline(_ host: String) -> String { f(.sessionsOffline, host) }
    static var sessionsOfflineHint: String { s(.sessionsOfflineHint) }
    static var sessionsConnect: String { s(.sessionsConnect) }
    /// «Не удалось загрузить разговоры: …» (this Mac).
    static func sessionsLoadFailedLocal(_ message: String) -> String { f(.sessionsLoadFailedLocal, message) }
    static var sessionsTimedOut: String { s(.sessionsTimedOut) }
    static var sessionsContinue: String { s(.sessionsContinue) }
    static func sessionsContinueIn(_ session: String) -> String { f(.sessionsContinueIn, session) }
    static var sessionsContinueNew: String { s(.sessionsContinueNew) }
    static var sessionsRestoreHelp: String { s(.sessionsRestoreHelp) }
    static func sessionsHelpSession(_ name: String) -> String { f(.sessionsHelpSession, name) }
    /// «Сессия deploy-logs: 2 вкладки».
    static func sessionsArchivedHelp(_ name: String, _ tabs: String) -> String { f(.sessionsArchivedHelp, name, tabs) }
    static func sessionsArchivedSince(_ date: String) -> String { f(.sessionsArchivedSince, date) }
    static var projectSessions: String { s(.projectSessions) }
    static var sessionsUnknownError: String { s(.sessionsUnknownError) }
    /// «Архив · 3» under an empty project (HD-125).
    static var sessionsUntitled: String { s(.sessionsUntitled) }
    static func sessionsTabs(_ n: Int) -> String { count(n, .sessionsTabOne, .sessionsTabFew, .sessionsTabMany) }


    /// Every tooltip of a clickable (icons-v2.html): «Действие — ⌥⌘I», or the action alone without a key.
    static func help(_ title: String, _ shortcut: Shortcut?) -> String {
        shortcut.map { "\(title) — \($0.label)" } ?? title
    }

    // Sidebar
    static var sectionPinned: String { s(.sectionPinned) }
    static var sectionArchived: String { s(.sectionArchived) }
    static var sectionSSHHosts: String { s(.sectionSSHHosts) }
    static var newTask: String { s(.newTask) }
    /// The sheet (⇧⌘N), where plain «Новый чат» makes one at once.
    static var newTaskSheet: String { s(.newTaskSheet) }
    static var newTaskHelp: String { s(.newTaskHelp) }
    static var archiveToggleHelp: String { s(.archiveToggleHelp) }
    static var hostsMenuHelp: String { s(.hostsMenuHelp) }
    static func newTaskIn(_ project: String) -> String { f(.newTaskIn, project) }
    static func newChatNoFolder(_ path: String) -> String { f(.newChatNoFolder, path) }
    static var folderBusy: String { s(.folderBusy) }
    static var newChatInCopy: String { s(.newChatInCopy) }
    static var newChatInCopyHelp: String { s(.newChatInCopyHelp) }
    static var newChatsInCopy: String { s(.newChatsInCopy) }
    static var newChatsInCopyNote: String { s(.newChatsInCopyNote) }
    static var copyBeingMade: String { s(.copyBeingMade) }
    static var copyFetching: String { s(.copyFetching) }
    static var copyNotMade: String { s(.copyNotMade) }
    static var copyInterrupted: String { s(.copyInterrupted) }
    static var copyGitRefused: String { s(.copyGitRefused) }
    static var copyGitFailed: String { s(.copyGitFailed) }
    static var copyNoBase: String { s(.copyNoBase) }
    static var startInProjectFolder: String { s(.startInProjectFolder) }
    static var inspectorNoCopyYet: String { s(.inspectorNoCopyYet) }
    static func copyBaseGone(_ branch: String) -> String { f(.copyBaseGone, branch) }
    private static func said(_ trouble: FetchTrouble, limit: Int) -> String {
        switch trouble {
        case .slow: f(.fetchSlow, Int32(clamping: limit))
        case .unreachable: s(.fetchNoConnection)
        case .refused: s(.fetchRefused)
        case .unknownHost: s(.fetchUnknownHost)
        case .other: s(.fetchNotDone)
        }
    }
    static func copyBaseUnknown(_ trouble: FetchTrouble, _ branch: String, limit: Int) -> String { f(.copyBaseUnknown, said(trouble, limit: limit), branch) }
    /// `date`: when the server was last seen to have the branch there; nil — not known, nothing is said of it.
    static func copyFromKnown(_ trouble: FetchTrouble, _ branch: String, _ date: Date?, limit: Int) -> String {
        guard let date else { return f(.copyFromKnown, said(trouble, limit: limit), branch) }
        let style = Date.FormatStyle(locale: Locale(identifier: resolve(language).rawValue)).day().month(.abbreviated)
        let thisYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
        return f(.copyFromKnownAt, said(trouble, limit: limit), branch, date.formatted(thisYear ? style.hour().minute() : style.year()))
    }
    static func copyNotMadeFor(_ chat: String) -> String { f(.copyNotMadeFor, chat) }
    static var addProject: String { s(.addProject) }
    static var addProjectEllipsis: String { s(.addProjectEllipsis) }
    static var restore: String { s(.restore) }
    static var rename: String { s(.rename) }
    static var pin: String { s(.pin) }
    static var unpin: String { s(.unpin) }
    static var archive: String { s(.archive) }
    static var folderMissing: String { s(.folderMissing) }
    static func statusLabel(_ state: AgentState) -> String {
        switch state {
        case .working: s(.statusWorking)
        case .waiting: s(.statusWaiting)
        case .done: s(.statusDone)
        case .failed: s(.statusFailed)
        case .idle: s(.statusIdle)
        case .limit: s(.statusLimit)
        case .unknown: s(.statusUnknown)
        }
    }
    // Out of sight (HD-191).
    static var unknownNoConnection: String { s(.unknownNoConnection) }
    static var unknownWasLost: String { s(.unknownWasLost) }
    static var unknownDeaf: String { s(.unknownDeaf) }
    static var unknownRelaunched: String { s(.unknownRelaunched) }
    static var unknownNoAnswer: String { s(.unknownNoAnswer) }
    /// «Последнее: ждал разрешения, 14:02».
    static func unknownLast(_ state: AgentState, permission: Bool, at clock: String) -> String {
        let word: Key = switch state {
        case .working: .lastWorking
        case .waiting: permission ? .lastPermission : .lastQuestion
        case .done: .lastDone
        case .failed: .lastFailed
        case .limit: .lastLimit
        case .idle, .unknown: .lastIdle
        }
        return f(.unknownLast, s(word), clock)
    }
    static var inboxNoConnection: String { s(.inboxNoConnection) }
    static var inboxWasLost: String { s(.inboxWasLost) }
    /// «лимит · до 20:20»: the state word with the reset time.
    static func limitUntil(_ clock: String) -> String { f(.limitUntil, clock) }
    static func rowWithStatus(_ name: String, _ state: AgentState) -> String { f(.rowWithStatus, name, statusLabel(state)) }
    static func rowWithStatusText(_ name: String, _ status: String) -> String { f(.rowWithStatus, name, status) }
    /// A done dot says whether its result was seen (HD-135); other states as `statusLabel`.
    static func statusLabel(_ state: AgentState, seen: Bool) -> String {
        state == .done ? s(seen ? .statusDoneSeen : .statusDoneNew) : statusLabel(state)
    }
    static var markUnread: String { s(.markUnread) }
    /// «ждёт 12 м», «ждёт 2 ч»: a waiting row's end after `rowWaitingMinutes`.
    static func rowWaitingMin(_ m: Int) -> String { f(.rowWaitingMin, m) }
    static func rowWaitingHour(_ h: Int) -> String { f(.rowWaitingHour, h) }
    /// «ждёт 4 мин»: the row's tooltip head.
    static func waitingFor(_ duration: String) -> String { f(.waitingFor, duration) }
    static func folderMissing(_ path: String) -> String { f(.folderMissingPath, path) }
    static func hostNotConnected(_ host: String) -> String { f(.hostNotConnected, host) }
    static func hostRefused(_ host: String, _ reason: String) -> String { f(.hostRefused, host, reason) }
    static func hostOffline(_ host: String) -> String { f(.hostOffline, host) }
    static var remoteNoGit: String { s(.remoteNoGit) }
    static var sessionDetached: String { s(.sessionDetached) }
    static var conversationNotLinked: String { s(.conversationNotLinked) }
    static func conversationLost(_ lost: LostConversation) -> String {
        switch lost {
        case .spoken: s(.conversationLost)
        case .unknown: s(.conversationLostUnknown)
        case .unreadable(let folder): f(.conversationLostUnreadable, tildePath(folder))
        case .notResumed: s(.conversationLostNotResumed)
        }
    }
    static func conversationsUnreadable(_ folder: String) -> String { f(.conversationsUnreadable, tildePath(folder)) }
    static var conversationNotResumed: String { s(.conversationNotResumed) }
    static var conversationMoving: String { s(.conversationMoving) }
    /// The folder of a deleted chat's conversations in the Trash, and the note in it (HD-192).
    static func removalFolder(_ chat: String, _ date: Date) -> String {
        f(.removalFolder, chat, date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()))
    }
    static var removalNoteFile: String { s(.removalNoteFile) }
    static func removalNoteText(_ chat: String, _ date: String, _ list: String) -> String { f(.removalNoteText, chat, date, list) }
    static var more: String { s(.more) }
    static var settings: String { s(.settings) }
    static var settingsHelp: String { s(.settingsHelp) }
    static var settingsEllipsis: String { s(.settingsEllipsis) }
    static var collapseSidebarHelp: String { s(.collapseSidebarHelp) }
    static var expandSidebarHelp: String { s(.expandSidebarHelp) }

    // Title bar, tabs, new-task sheet
    static var inspectorHelp: String { s(.inspectorHelp) }
    static var diffUnavailable: String { s(.diffUnavailable) }
    static var newTabHelp: String { s(.newTabHelp) }
    static var closeTabHelp: String { s(.closeTabHelp) }
    static var allTabsHelp: String { s(.allTabsHelp) }
    static var taskNamePlaceholder: String { s(.taskNamePlaceholder) }
    static var taskPromptPlaceholder: String { s(.taskPromptPlaceholder) }
    static var createWaitsRepo: String { s(.createWaitsRepo) }
    static var createNeedsBase: String { s(.createNeedsBase) }
    static var escCancel: String { s(.escCancel) }
    static var cancel: String { s(.cancel) }
    static var create: String { s(.create) }
    static var branchInvalid: String { s(.branchInvalid) }
    static func branchExists(_ name: String) -> String { f(.branchExists, name) }
    // Branch switcher (HD-114): «Есть незакоммиченные изменения (3 файла).»
    static func branchDirty(_ files: String) -> String { f(.branchDirty, files) }
    static var branchDirtyHint: String { s(.branchDirtyHint) }
    static var branchDirtyNewHint: String { s(.branchDirtyNewHint) }
    static func branchCheckedOutInChat(_ branch: String, _ chat: String) -> String { f(.branchCheckedOutInChat, branch, chat) }
    static func branchInArchivedCopy(_ branch: String, _ chat: String) -> String { f(.branchInArchivedCopy, branch, chat) }
    static func branchCheckedOutAt(_ branch: String, _ path: String) -> String { f(.branchCheckedOutAt, branch, path) }
    static func branchIgnoredOverwrite(_ files: String) -> String { f(.branchIgnoredOverwrite, files) }
    /// `op` is git's own word: merge, rebase, am, cherry-pick, revert, bisect.
    static func branchOperationInProgress(_ op: String) -> String { f(.branchOperationInProgress, op) }
    static var fetchFailed: String { s(.fetchFailed) }
    static var createWithoutFetch: String { s(.createWithoutFetch) }
    static var fetchCancelled: String { s(.fetchCancelled) }
    static var noCommits: String { s(.noCommits) }
    static var worktreeLabel: String { s(.worktreeLabel) }
    static var newBranch: String { s(.newBranch) }
    static var whereToWork: String { s(.whereToWork) }
    static var whereFolder: String { s(.whereFolder) }
    /// «Ветка» / «Коммит» before the folder's mono HEAD: «Ветка `main`. Изменения увидят все чаты проекта.»
    static var whereFolderBranch: String { s(.whereFolderBranch) }
    static var whereFolderCommit: String { s(.whereFolderCommit) }
    static var whereFolderShared: String { s(.whereFolderShared) }
    static var whereCopy: String { s(.whereCopy) }
    static var whereCopyHint: String { s(.whereCopyHint) }
    static var copyNeedsCommit: String { s(.copyNeedsCommit) }
    static var branchFrom: String { s(.branchFrom) }
    static func taskFor(_ agent: String) -> String { f(.taskFor, agent) }
    static var taskLater: String { s(.taskLater) }
    static func chatNumbered(_ n: Int) -> String { f(.chatNumbered, n) }
    static var createHelp: String { s(.createHelp) }
    static var refreshHelp: String { s(.refreshHelp) }
    static var searchBranches: String { s(.searchBranches) }
    static var branchesRemote: String { s(.branchesRemote) }
    static var branchesLocal: String { s(.branchesLocal) }
    static var branchDefault: String { s(.branchDefault) }
    static var branchTask: String { s(.branchTask) }
    static var switcherSearch: String { s(.switcherSearch) }
    static var switcherLocal: String { s(.switcherLocal) }
    static var switcherRemote: String { s(.switcherRemote) }
    static var branchCurrent: String { s(.branchCurrent) }
    static func branchInChatNote(_ chat: String) -> String { f(.branchInChatNote, chat) }
    static var branchInFolderNote: String { s(.branchInFolderNote) }
    static var branchCopyName: String { s(.branchCopyName) }
    static func branchNewFrom(_ head: String) -> String { f(.branchNewFrom, head) }
    static var branchCreate: String { s(.branchCreate) }
    static func branchCreateNamed(_ name: String) -> String { f(.branchCreateNamed, name) }
    static var branchNamePrompt: String { s(.branchNamePrompt) }
    static func branchFromCurrent(_ head: String) -> String { f(.branchFromCurrent, head) }
    static func branchSwitching(_ name: String) -> String { f(.branchSwitching, name) }
    static func branchCreating(_ name: String) -> String { f(.branchCreating, name) }
    static var branchesLoading: String { s(.branchesLoading) }
    static var branchSwitchHint: String { s(.branchSwitchHint) }
    static func branchDirtyRepo(_ files: String) -> String { f(.branchDirtyRepo, files) }
    static func branchSwitched(_ name: String) -> String { f(.branchSwitched, name) }
    static func branchCreated(_ name: String) -> String { f(.branchCreated, name) }
    static func updatedAgo(_ age: String) -> String { f(.updatedAgo, age) }
    static var justNow: String { s(.justNow) }
    static func minutesAgo(_ n: Int) -> String { f(.minutesAgo, n) }
    static func hoursAgo(_ n: Int) -> String { f(.hoursAgo, n) }
    static func daysAgo(_ n: Int) -> String { f(.daysAgo, n) }

    // Terminal area, alerts, menus
    static var configNotApplied: String { s(.configNotApplied) }
    static var usingDefaults: String { s(.usingDefaults) }
    static func launchFailed(_ error: String) -> String { f(.launchFailed, error) }
    static var terminalCreateFailed: String { s(.terminalCreateFailed) }
    static var exited: String { s(.exited) }
    static func exitedWithCode(_ code: Int32) -> String { f(.exitedWithCode, code) }
    static var relaunchHint: String { s(.relaunchHint) }
    static var emptyNoTask: String { s(.emptyNoTask) }
    static var emptyNoTabs: String { s(.emptyNoTabs) }
    static var terminalTab: String { s(.terminalTab) }
    public static func stateCorrupt(_ path: String) -> String { f(.stateCorrupt, path) }
    public static func stateUnreadable(_ path: String) -> String { f(.stateUnreadable, path) }
    static var stateNewer: String { s(.stateNewer) }
    static func stateNewerInfo(_ path: String) -> String { f(.stateNewerInfo, path) }

    /// Installed into GhosttyBridge (`TerminalSurfaceView.clipboardPromptText`) by the main window.
    static func clipboardPromptText() -> ClipboardPromptText {
        ClipboardPromptText(readClipboard: s(.clipboardRead), pasteUnsafe: s(.clipboardPasteUnsafe),
                            allow: s(.allow), cancel: cancel)
    }
    public static var ghosttyFailed: String { s(.ghosttyFailed) }
    public static var retry: String { s(.retry) }
    public static var quit: String { s(.quit) }
    static var menuHide: String { s(.menuHide) }
    static var menuQuit: String { s(.menuQuit) }
    static var menuEdit: String { s(.menuEdit) }
    static var undo: String { s(.undo) }
    static var redo: String { s(.redo) }
    static var cut: String { s(.cut) }
    static var copy: String { s(.copy) }
    static var paste: String { s(.paste) }
    static var selectAll: String { s(.selectAll) }

    // Settings
    static var languageTitle: String { s(.languageTitle) }
    static var languageSystem: String { s(.languageSystem) }
    static var languageRu: String { s(.languageRu) }
    static var languageEn: String { s(.languageEn) }
    static var defaultAgent: String { s(.defaultAgent) }
    static var paneNew: String { s(.paneNew) }
    static var paneEditorCap: String { s(.paneEditorCap) }
    static var continueTitle: String { s(.continueTitle) }
    static var closePane: String { s(.closePane) }
    static var detachPane: String { s(.detachPane) }
    static var dropRight: String { s(.dropRight) }
    static var dropLeft: String { s(.dropLeft) }
    static var dropUp: String { s(.dropUp) }
    static var dropDown: String { s(.dropDown) }
    static var paneAgentWorking: String { s(.paneAgentWorking) }
    static var paneAgentWorkingInfo: String { s(.paneAgentWorkingInfo) }
    static var tabAgentWorkingInfo: String { s(.tabAgentWorkingInfo) }
    static var editor: String { s(.editor) }
    static var externalEditor: String { s(.externalEditor) }
    static var externalEditorPlaceholder: String { s(.externalEditorPlaceholder) }
    static var appearance: String { s(.appearance) }
    static var themeTitle: String { s(.themeTitle) }
    static var themeGraphite: String { s(.themeGraphite) }
    static var settingsGeneral: String { s(.settingsGeneral) }
    static var settingsNotifications: String { s(.settingsNotifications) }
    static var settingsIntegrations: String { s(.settingsIntegrations) }
    static var settingsAdvanced: String { s(.settingsAdvanced) }
    static var configFile: String { s(.configFile) }
    static var showInFinder: String { s(.showInFinder) }
    static var pillInstalled: String { s(.pillInstalled) }
    static var pillMissing: String { s(.pillMissing) }
    static var pillOutdated: String { s(.pillOutdated) }
    static var pillUnavailable: String { s(.pillUnavailable) }
    static var pillChecking: String { s(.pillChecking) }
    static var pillError: String { s(.pillError) }
    static var sectionProjectTitle: String { s(.sectionProjectTitle) }
    static var sectionToolsTitle: String { s(.sectionToolsTitle) }
    static func saveFailed(_ error: String) -> String { f(.saveFailed, error) }
    static var integrationSaveFailed: String { s(.integrationSaveFailed) }
    static var notificationsTitle: String { s(.notificationsTitle) }
    static var limitNotificationsTitle: String { s(.limitNotificationsTitle) }
    static var limitNotificationsHelp: String { f(.limitNotificationsHelp, intLimitsTitle, s(.settingsIntegrations)) }
    static var toggleOn: String { s(.toggleOn) }
    static var toggleOff: String { s(.toggleOff) }
    static func agentPermission(_ agent: String) -> String { f(.agentPermission, agent) }
    static func agentQuestion(_ agent: String) -> String { f(.agentQuestion, agent) }
    static func agentDone(_ agent: String) -> String { f(.agentDone, agent) }
    static func agentFailed(_ agent: String) -> String { f(.agentFailed, agent) }
    static func agentLimit(_ agent: String) -> String { f(.agentLimit, agent) }
    static var notifyPermissionTitle: String { s(.notifyPermissionTitle) }
    static var notifyQuestionTitle: String { s(.notifyQuestionTitle) }
    static var notifyDoneTitle: String { s(.notifyDoneTitle) }
    static var notifyFailedTitle: String { s(.notifyFailedTitle) }
    static var soundTitle: String { s(.soundTitle) }
    static var soundNone: String { s(.soundNone) }
    static var soundDefault: String { s(.soundDefault) }
    static var allowFromNotificationTitle: String { s(.allowFromNotificationTitle) }
    static var allowFromNotificationHelp: String { s(.allowFromNotificationHelp) }
    static var notifyWhenActiveTitle: String { s(.notifyWhenActiveTitle) }
    static var notifyWhenActiveHelp: String { s(.notifyWhenActiveHelp) }
    static var notificationPermissionTitle: String { s(.notificationPermissionTitle) }
    static var notificationsAllowedInSystem: String { s(.notificationsAllowedInSystem) }
    static var notificationsNotAsked: String { s(.notificationsNotAsked) }
    static var notificationsDeniedInSystem: String { s(.notificationsDeniedInSystem) }
    static var openSystemSettings: String { s(.openSystemSettings) }
    static var urgentNotice: String { s(.urgentNotice) }
    static var muteSession: String { s(.muteSession) }
    static var unmuteSession: String { s(.unmuteSession) }
    static var projectNotificationsTitle: String { s(.projectNotificationsTitle) }
    static var mutedSessionHelp: String { s(.mutedSessionHelp) }
    /// The project menu item: the current mode, a click moves to the next.
    static func projectNotificationsItem(_ mode: ProjectNotifications) -> String {
        switch mode {
        case .all: s(.projectNotificationsAll)
        case .urgent: s(.projectNotificationsUrgent)
        case .off: s(.projectNotificationsOff)
        }
    }
    static func notifySegment(_ mode: ProjectNotifications) -> String {
        switch mode {
        case .all: s(.notifySegmentAll)
        case .urgent: s(.notifySegmentUrgent)
        case .off: s(.notifySegmentOff)
        }
    }
    static var noticeOpen: String { s(.noticeOpen) }
    static var noticeRelaunch: String { s(.noticeRelaunch) }
    /// An agent's process that ended (HD-160): «процесс завершён (код 3)», -1 — without the code.
    static func agentExited(_ code: Int32) -> String { code < 0 ? s(.agentExited) : f(.agentExitedCode, code) }
    static var noticeAllow: String { s(.noticeAllow) }
    static var noticeReply: String { s(.noticeReply) }
    static var noticeSend: String { s(.noticeSend) }
    static var noticeOpenLimits: String { s(.noticeOpenLimits) }
    /// «Работают агенты: 1, субагенты: 2, фоновые команды: 1. Выйти?»
    static func quitWork(_ w: QuitWork) -> String { quitWork(.quitWork, w) }
    /// «Остановятся агенты: 1, фоновые команды: 1» below a question about unsaved text.
    static func quitWorkStops(_ w: QuitWork) -> String { quitWork(.quitWorkStops, w) }
    private static func quitWork(_ key: Key, _ w: QuitWork) -> String {
        let parts = [(w.agents, Key.quitAgents), (w.subagents, .quitSubagents), (w.commands, .quitCommands), (w.others, .quitProcesses), (w.scheduled, .quitScheduled)]
            .filter { $0.0 > 0 }.map { f($0.1, $0.0) }.joined(separator: ", ")
        let text = f(key, parts)
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    // Keep awake
    static var keepAwakeTitle: String { s(.keepAwakeTitle) }
    static var keepAwakeHint: String { f(.keepAwakeHint, keepScreenOn) }
    static var keepAwakeOffHelp: String { s(.keepAwakeOffHelp) }
    static func keepAwakeActiveHelp(_ n: Int) -> String { f(.keepAwakeActiveHelp, n) }
    static var keepAwakeGraceHelp: String { s(.keepAwakeGraceHelp) }
    static var keepAwakeScreenHelp: String { s(.keepAwakeScreenHelp) }
    static var keepScreenOn: String { s(.keepScreenOn) }
    /// The cup's tooltip: the state (for agents — how many work, or the 2-min grace) and what a click does.
    static func keepAwakeHelp(_ look: KeepAwakeLook, working: Int) -> String {
        switch look {
        case .idle: keepAwakeOffHelp
        case .agents: working > 0 ? keepAwakeActiveHelp(working) : keepAwakeGraceHelp
        case .screen: keepAwakeScreenHelp
        }
    }
    static var agentsWorkingInfo: String { s(.agentsWorkingInfo) }

    // Integrations (Settings)
    static var integrationClaude: String { s(.integrationClaude) }
    static var integrationCodex: String { s(.integrationCodex) }
    static var integrationInstalled: String { s(.integrationInstalled) }
    static var integrationStatuslineByUser: String { s(.integrationStatuslineByUser) }
    static var integrationOutdated: String { s(.integrationOutdated) }
    static var hooksMissing: String { s(.hooksMissing) }
    static var codexNotifyMissing: String { s(.codexNotifyMissing) }
    static var installEllipsis: String { s(.installEllipsis) }
    static var updateEllipsis: String { s(.updateEllipsis) }
    static var removeIntegration: String { s(.removeIntegration) }
    static var codexNotFound: String { s(.codexNotFound) }
    static var codexLookup: String { s(.codexLookup) }
    static var integrationNeedsApp: String { s(.integrationNeedsApp) }
    static var integrationMCP: String { s(.integrationMCP) }
    static var statuslineTitle: String { s(.statuslineTitle) }
    static var statuslineShow: String { s(.statuslineShow) }
    static var statuslineHangar: String { s(.statuslineHangar) }
    static var statuslineUser: String { s(.statuslineUser) }
    static var statuslineHangarHelp: String { s(.statuslineHangarHelp) }
    static func statuslineUserHelp(_ command: String) -> String { f(.statuslineUserHelp, command) }
    static var statuslineNoOwnHelp: String { s(.statuslineNoOwnHelp) }
    static var statuslinePreview: String { s(.statuslinePreview) }
    static var statuslineUserPreview: String { s(.statuslineUserPreview) }
    static var statuslineParts: String { s(.statuslineParts) }
    static var statuslineNeedsIntegration: String { s(.statuslineNeedsIntegration) }
    static var statuslineChipHelp: String { s(.statuslineChipHelp) }
    static var statuslineMoveLeft: String { s(.statuslineMoveLeft) }
    static var statuslineMoveRight: String { s(.statuslineMoveRight) }
    static var statuslineSegModel: String { s(.statuslineSegModel) }
    static var statuslineSegContext: String { s(.statuslineSegContext) }
    static var statuslineSegFiveHour: String { s(.statuslineSegFiveHour) }
    static var statuslineSegWeek: String { s(.statuslineSegWeek) }
    static var statuslineSegBranch: String { s(.statuslineSegBranch) }
    static var statuslineSegEffort: String { s(.statuslineSegEffort) }
    static var fileReadOnly: String { s(.fileReadOnly) }
    static var statuslineProjects: String { s(.statuslineProjects) }
    static var statuslineProjectsHelp: String { s(.statuslineProjectsHelp) }
    static var statuslineOverridden: String { s(.statuslineOverridden) }
    static var statuslineNotIgnored: String { s(.statuslineNotIgnored) }
    static func statuslineFailed(_ why: String) -> String { f(.statuslineFailed, why) }
    static var copyCommand: String { s(.copyCommand) }
    static var commandCopied: String { s(.commandCopied) }
    static var mcpHint: String { s(.mcpHint) }
    static var dockBadgeTitle: String { s(.dockBadgeTitle) }
    static func dockBadgeHelp(banners: Bool) -> String { s(banners ? .dockBadgeHelp : .dockBadgeHelpQuiet) }
    static func settingsInvalidJSON(_ line: Int) -> String { f(.settingsInvalidJSON, line) }
    static var settingsUnsupported: String { s(.settingsUnsupported) }
    static var fileChanged: String { s(.fileChanged) }
    static var codexConfigUnsupported: String { s(.codexConfigUnsupported) }
    static func integrationWriteFailed(_ error: String) -> String { f(.integrationWriteFailed, error) }
    static func integrationConfirmTitle(_ path: String) -> String { f(.integrationConfirmTitle, path) }
    static func backupWillBeCreated(_ path: String) -> String { f(.backupWillBeCreated, path) }
    static func backupCreated(_ path: String) -> String { f(.backupCreated, path) }
    static func linesUnchanged(_ n: Int) -> String { f(.linesUnchanged, n) }
    static var apply: String { s(.apply) }
    static var moveToApplications: String { s(.moveToApplications) }
    static var integrationChecking: String { s(.integrationChecking) }

    // Subscription limits
    static var limitSession: String { s(.limitSession) }
    static var limitSessionShort: String { s(.limitSessionShort) }
    static var limitWeekShort: String { s(.limitWeekShort) }
    static var limitNoData: String { s(.limitNoData) }
    static var limitWeekAll: String { s(.limitWeekAll) }
    static var limitWeek: String { s(.limitWeek) }
    static func limitWeekModel(_ model: String) -> String { f(.limitWeekModel, model) }
    static func resetIn(_ duration: String, _ time: String) -> String { f(.resetIn, duration, time) }
    static func durationMin(_ m: Int) -> String { f(.durationMin, m) }
    static var durationUnderMin: String { s(.durationUnderMin) }
    static func durationHour(_ h: Int) -> String { f(.durationHour, h) }
    static func durationHourMin(_ h: Int, _ m: Int) -> String { f(.durationHourMin, h, m) }
    static func durationDayHour(_ d: Int, _ h: Int) -> String { f(.durationDayHour, d, h) }
    static func limitAlmost(_ agent: String, _ percent: Int) -> String { f(.limitAlmost, agent, Int32(clamping: percent)) }
    static func limitReached(_ agent: String) -> String { f(.limitReached, agent) }
    static var limitBadgeAlmost: String { s(.limitBadgeAlmost) }
    static var limitBadgeFull: String { s(.limitBadgeFull) }
    static var limitsShortcutHint: String { s(.limitsShortcutHint) }
    static var refresh: String { s(.refresh) }
    static var limitsHelp: String { s(.limitsHelp) }
    static var refreshLimitsHelp: String { s(.refreshLimitsHelp) }
    static var claudeLimitsHint: String { s(.claudeLimitsHint) }
    static var claudeLimitsHintHelp: String { s(.claudeLimitsHintHelp) }
    static var codexLimitsFailed: String { s(.codexLimitsFailed) }

    // Actions (context menus), project settings
    static var revealInFinder: String { s(.revealInFinder) }
    static var copyPath: String { s(.copyPath) }
    static var linkNotFound: String { s(.linkNotFound) }
    static func terminalLinkMissing(_ a: String) -> String { f(.terminalLinkMissing, a) }
    static var allWaiting: String { s(.allWaiting) }
    static var waitingElsewhere: String { s(.waitingElsewhere) }
    static func waitingMore(_ n: Int) -> String { f(.waitingMore, n) }
    static var allWaitingClose: String { s(.allWaitingClose) }
    static var nobodyWaiting: String { s(.nobodyWaiting) }
    static var inbox: String { s(.inbox) }
    static var inboxRecentDone: String { s(.inboxRecentDone) }
    static var inboxDismiss: String { s(.inboxDismiss) }
    static var inboxClear: String { s(.inboxClear) }
    static func openIn(_ arg: String) -> String { f(.openIn, arg) }
    static func openFailed(_ arg: String) -> String { f(.openFailed, arg) }
    static var deletePermanently: String { s(.deletePermanently) }
    static func deleteTaskConfirm(_ arg: String) -> String { f(.deleteTaskConfirm, arg) }
    static var deleteTaskInfo: String { s(.deleteTaskInfo) }
    static var alsoDeleteWorktree: String { s(.alsoDeleteWorktree) }
    static var deleteAnyway: String { s(.deleteAnyway) }
    static var worktreeRemoveFailed: String { s(.worktreeRemoveFailed) }
    static func branchKept(_ name: String) -> String { f(.branchKept, name) }
    static var delete: String { s(.delete) }
    static var projectSettingsEllipsis: String { s(.projectSettingsEllipsis) }
    static var projectSettings: String { s(.projectSettings) }
    static var removeFromHangar: String { s(.removeFromHangar) }
    static func removeProjectConfirm(_ arg: String) -> String { f(.removeProjectConfirm, arg) }
    static var removeProjectInfo: String { s(.removeProjectInfo) }
    static var remove: String { s(.remove) }
    static var splitRight: String { s(.splitRight) }
    static var splitDown: String { s(.splitDown) }
    static var closeTab: String { s(.closeTab) }
    static var drawerTitle: String { s(.drawerTitle) }
    static var drawerToggle: String { s(.drawerToggle) }
    static var drawerHelp: String { s(.drawerHelp) }
    static var projectName: String { s(.projectName) }
    static var projectPath: String { s(.projectPath) }
    static var chooseEllipsis: String { s(.chooseEllipsis) }
    static var defaultBranch: String { s(.defaultBranch) }
    static var creatingWorktreeWait: String { s(.creatingWorktreeWait) }
    static func worktreeRootInsideProject(_ sibling: String) -> String { f(.worktreeRootInsideProject, sibling) }
    static var worktreesInsideNotice: String { s(.worktreesInsideNotice) }
    static var keepWorktreesBeside: String { s(.keepWorktreesBeside) }
    static func keepWorktreesBesideHelp(_ folder: String) -> String { f(.keepWorktreesBesideHelp, folder) }
    static var worktreeFolder: String { s(.worktreeFolder) }
    static func worktreeRootHint(_ folder: String) -> String { f(.worktreeRootHint, folder) }
    static var worktreeCopy: String { s(.worktreeCopy) }
    static var worktreeCopyHelp: String { s(.worktreeCopyHelp) }
    static var setupCommand: String { s(.setupCommand) }
    static var setupCommandHelp: String { s(.setupCommandHelp) }
    static var setupCommandNote: String { s(.setupCommandNote) }
    static var setupCommandPlaceholder: String { s(.setupCommandPlaceholder) }
    static var worktreeFolderNote: String { s(.worktreeFolderNote) }
    static var worktreeCopyNote: String { s(.worktreeCopyNote) }
    static var setupCommandSuggested: String { s(.setupCommandSuggested) }
    static var afterCreate: String { s(.afterCreate) }
    static var afterCreateSuggestedHelp: String { s(.afterCreateSuggestedHelp) }
    static func copyingEntry(_ entry: String) -> String { f(.copyingEntry, entry) }
    static func copyFailed(_ reason: String) -> String { f(.copyFailed, reason) }
    static var pathMustBeAbsolute: String { s(.pathMustBeAbsolute) }
    static func branchAuto(_ value: String) -> String { f(.branchAuto, value) }
    static var save: String { s(.save) }
    // Inspector (`%d` keys take Int32: String(format:) reads 32 bits)
    /// «1 файл / 2 файла / 5 файлов»; en has one/other only (few = many there).
    static func fileCount(_ n: Int) -> String { count(n, .fileCountOne, .fileCountFew, .fileCountMany) }
    static var statusShowChanges: String { s(.statusShowChanges) }
    static var thisMac: String { s(.thisMac) }
    static var notifySectionEvents: String { s(.notifySectionEvents) }
    static var notifySectionSystem: String { s(.notifySectionSystem) }
    // Session rows (redesign v1): «ждёт · 1 агент», «работает · 2 субагента», «нет агентов · 1 вкладка»
    static func count(_ n: Int, _ one: Key, _ few: Key, _ many: Key) -> String {
        // Russian has three forms by the last digits; English only «1» vs the rest (21 results, not 21 result).
        let form = resolve(language) == .ru ? pluralForm(n) : abs(n) == 1 ? .one : .many
        let key: Key = switch form {
        case .one: one
        case .few: few
        case .many: many
        }
        return f(key, Int32(clamping: n))
    }
    static func agentCount(_ n: Int) -> String { count(n, .agentCountOne, .agentCountFew, .agentCountMany) }
    static func subagentCount(_ n: Int) -> String { count(n, .subagentCountOne, .subagentCountFew, .subagentCountMany) }
    static func tabCount(_ n: Int) -> String { count(n, .tabCountOne, .tabCountFew, .tabCountMany) }
    static var noAgents: String { s(.noAgents) }
    /// The row's short state word: «ждёт», not the tab's «ждёт ответа».
    static func rowStatus(_ state: AgentState) -> String { state == .waiting ? s(.rowWaiting) : statusLabel(state) }
    static var sessionsViewHelp: String { s(.sessionsViewHelp) }
    static var showFiles: String { s(.showFiles) }
    static var segmentFiles: String { s(.segmentFiles) }
    static var openInEditorTab: String { s(.openInEditorTab) }
    static var copyRelativePath: String { s(.copyRelativePath) }
    static var sendPathToChat: String { s(.sendPathToChat) }
    static var sendToChatNoAgent: String { s(.sendToChatNoAgent) }
    static var sendToChatRefused: String { s(.sendToChatRefused) }
    static var sendToChatRefusedInfo: String { s(.sendToChatRefusedInfo) }
    static var taskArchived: String { s(.taskArchived) }
    static var undoArchive: String { s(.undoArchive) }
    static func chatsArchived(_ n: Int) -> String { n == 1 ? taskArchived : f(.chatsArchivedMany, Int32(clamping: n)) }
    static var undoIncomplete: String { s(.undoIncomplete) }
    static func chatBack(_ chat: String, in place: String) -> String { f(.chatBack, chat, place) }
    static var removeProjectCopies: String { s(.removeProjectCopies) }
    static func archiveRiskTitle(_ chat: String) -> String { f(.archiveRiskTitle, chat) }
    static func deleteRiskTitle(_ chat: String) -> String { f(.deleteRiskTitle, chat) }
    static var archiveChanged: String { s(.archiveChanged) }
    static func riskUnsaved(_ files: String) -> String { f(.riskUnsaved, files) }
    static func riskAgent(_ chats: String) -> String { f(.riskAgent, chats) }
    static func riskProgram(_ names: String) -> String { f(.riskProgram, names) }
    static var programUnknown: String { s(.programUnknown) }
    static var programUnknownInfo: String { s(.programUnknownInfo) }
    static func programRunning(_ names: String) -> String { f(.programRunning, names) }
    static var tabProgramInfo: String { s(.tabProgramInfo) }
    static var paneProgramInfo: String { s(.paneProgramInfo) }
    static func programsQuit(_ names: String) -> String { f(.programsQuit, names) }
    static var programsQuitInfo: String { s(.programsQuitInfo) }
    static var riskGoesLater: String { s(.riskGoesLater) }
    static func riskGoesLaterIn(_ chat: String) -> String { f(.riskGoesLaterIn, chat) }
    static var riskGoesNow: String { s(.riskGoesNow) }
    static func riskMore(_ n: Int) -> String { f(.riskMore, Int32(clamping: n)) }
    static func riskUncommitted(_ files: String) -> String { f(.riskUncommitted, files) }
    static func riskIgnored(_ files: String) -> String { f(.riskIgnored, files) }
    static func riskHidden(_ files: String) -> String { f(.riskHidden, files) }
    static func riskSubmodules(_ names: String) -> String { f(.riskSubmodules, names) }
    static func riskUnchecked(_ names: String) -> String { f(.riskUnchecked, names) }
    static func riskNested(_ paths: String) -> String { f(.riskNested, paths) }
    static func riskOperation(_ name: String) -> String { f(.riskOperation, name) }
    static func riskSaved(_ branch: String) -> String { f(.riskSaved, branch) }
    static func riskLocked(_ reason: String) -> String { f(.riskLocked, reason) }
    static var riskLockedNoReason: String { s(.riskLockedNoReason) }
    static var archiveAnyway: String { s(.archiveAnyway) }
    static var archiveFailed: String { s(.archiveFailed) }
    static var restoreFailed: String { s(.restoreFailed) }
    static var restoreOtherRepo: String { s(.restoreOtherRepo) }
    static func restoreOtherRepoInfo(_ path: String, _ repo: String) -> String { f(.restoreOtherRepoInfo, path, repo) }
    static func restoreHeld(_ chat: String) -> String { f(.restoreHeld, chat) }
    static func restoreHeldInfo(_ branch: String?) -> String { branch.map { f(.restoreHeldInfo, $0) } ?? s(.restoreHeldDetached) }
    static func restoreHeldByRemoval(_ branch: String?) -> String { branch.map { f(.restoreHeldByRemoval, $0) } ?? s(.restoreHeldByRemovalDetached) }
    static func restoreOtherRepoHere(_ path: String) -> String { f(.restoreOtherRepoHere, path) }
    static var restoreNoProject: String { s(.restoreNoProject) }
    static func restoreNoProjectInfo(_ path: String) -> String { f(.restoreNoProjectInfo, path) }
    static var restoredTooLate: String { s(.restoredTooLate) }
    static func restoredTooLateInfo(_ branch: String) -> String { f(.restoredTooLateInfo, branch) }
    static var restoredLeaving: String { s(.restoredLeaving) }
    static func restoredLeavingInfo(_ folder: String) -> String { f(.restoredLeavingInfo, folder) }
    static var orphanKept: String { s(.orphanKept) }
    static func branchGone(_ name: String) -> String { f(.branchGone, name) }
    static var branchGoneInfo: String { s(.branchGoneInfo) }
    static var restoreWithoutWorktree: String { s(.restoreWithoutWorktree) }
    static var keepAwakeShort: String { s(.keepAwakeShort) }
    static func segmentChanges(_ n: Int) -> String { f(.segmentChanges, Int32(clamping: n)) }
    static var segmentChangesTitle: String { s(.segmentChangesTitle) }
    static var changesWholeBranch: String { s(.changesWholeBranch) }
    static func changesHintToBase(_ branch: String) -> String { f(.changesHintToBase, branch) }
    static var changesHintUncommitted: String { s(.changesHintUncommitted) }
    static var changesHintToUncommitted: String { s(.changesHintToUncommitted) }
    static func baseMissing(_ branch: String) -> String { f(.baseMissing, branch) }
    static var baseMissingUnknown: String { s(.baseMissingUnknown) }
    static var noChanges: String { s(.noChanges) }
    static func statusTruncated(_ n: Int) -> String { f(.statusTruncated, Int32(clamping: n)) }
    static func filesTruncated(_ n: Int) -> String { f(.filesTruncated, Int32(clamping: n)) }
    static func gitFailed(_ message: String) -> String { f(.gitFailed, message) }
    static var inspectorWorktreeMoved: String { s(.inspectorWorktreeMoved) }
    static var inspectorWorktreeMissing: String { s(.inspectorWorktreeMissing) }
    static func copyFollowed(_ folder: String) -> String { f(.copyFollowed, folder) }
    static func worktreeMovedTo(_ path: String) -> String { f(.worktreeMovedTo, path) }
    static func removingCopy(_ name: String) -> String { f(.removingCopy, name) }
    static func removeCopyFailed(_ name: String) -> String { f(.removeCopyFailed, name) }
    static func copyKept(_ name: String, _ why: String) -> String { f(.copyKept, name, why) }
    static var keptNotACopy: String { s(.keptNotACopy) }
    static var keptNoMark: String { s(.keptNoMark) }
    static func restoreFolderLost(_ branch: String, _ path: String) -> String { f(.restoreFolderLost, branch, path, shellQuote(path)) }
    static var keptDeclined: String { s(.keptDeclined) }
    static var keptHalfMade: String { s(.keptHalfMade) }
    static func keptForgotten(_ folder: String) -> String { f(.keptForgotten, folder) }
    static var keptChanged: String { s(.keptChanged) }
    static func keptChangedFile(_ file: String) -> String { f(.keptChangedFile, file) }
    static var keptRestoreFailed: String { s(.keptRestoreFailed) }
    static func worktreeNotFound(_ path: String) -> String { f(.worktreeNotFound, path) }
    static var relinkWorktree: String { s(.relinkWorktree) }
    static var relinkWorktreeHelp: String { s(.relinkWorktreeHelp) }
    static func agentInCopy(_ path: String, branch: String?) -> String {
        branch.map { f(.agentInCopy, path, $0) } ?? f(.agentInCopyDetached, path)
    }
    static var adoptCopy: String { s(.adoptCopy) }
    static var adoptCopyHelp: String { s(.adoptCopyHelp) }
    static var adoptCopyDetached: String { s(.adoptCopyDetached) }
    static var hideAgentBar: String { s(.hideAgentBar) }
    static func worktreesNotIgnoredNotice(_ paths: String) -> String { f(.worktreesNotIgnoredNotice, paths) }
    static func excludeWillAdd(_ lines: String) -> String { f(.excludeWillAdd, lines) }
    static var hideFromGitButtonLong: String { s(.hideFromGitButtonLong) }
    static var notGitNoCopies: String { s(.notGitNoCopies) }
    static var preparingConversation: String { s(.preparingConversation) }

    // Git tab (redesign v1 §4)
    static var segmentGit: String { s(.segmentGit) }
    static var showGit: String { s(.showGit) }
    static var worktreeTag: String { s(.worktreeTag) }
    static func chatCopyFolder(_ path: String) -> String { f(.chatCopyFolder, path) }
    static var gitBranch: String { s(.gitBranch) }
    static var gitBranches: String { s(.gitBranches) }
    static var gitLocal: String { s(.gitLocal) }
    static var gitRemote: String { s(.gitRemote) }
    static var gitFetchHelp: String { s(.gitFetchHelp) }
    static var gitSearch: String { s(.gitSearch) }
    static var gitAllBranches: String { s(.gitAllBranches) }
    static var gitAuthor: String { s(.gitAuthor) }
    static var gitAllAuthors: String { s(.gitAllAuthors) }
    static var gitFindAuthor: String { s(.gitFindAuthor) }
    static var gitDate: String { s(.gitDate) }
    static var gitAnyDate: String { s(.gitAnyDate) }
    static func gitDateRange(_ r: GitDateRange) -> String {
        switch r {
        case .today: s(.gitToday)
        case .week: s(.gitWeek)
        case .month: s(.gitMonth)
        }
    }
    static var gitPath: String { s(.gitPath) }
    static var gitPathPlaceholder: String { s(.gitPathPlaceholder) }
    static var gitAnyPath: String { s(.gitAnyPath) }
    static var gitCommit: String { s(.gitCommit) }
    static var gitCommits: String { s(.gitCommits) }
    static var gitCopyHash: String { s(.gitCopyHash) }
    static func gitParents(_ n: Int) -> String { f(.gitParents, Int32(clamping: n)) }
    static var gitNoCommits: String { s(.gitNoCommits) }
    static var gitNothingFound: String { s(.gitNothingFound) }
    static var gitYesterday: String { s(.gitYesterday) }
    static func gitTodayAt(_ time: String) -> String { f(.gitTodayAt, time) }
    static func gitYesterdayAt(_ time: String) -> String { f(.gitYesterdayAt, time) }
    static var gitResizeHelp: String { s(.gitResizeHelp) }
    static func gitAheadBehind(_ ahead: Int, _ behind: Int, _ upstream: String) -> String {
        f(.gitAheadBehind, Int32(clamping: ahead), Int32(clamping: behind), upstream)
    }
    static var gitClearFilter: String { s(.gitClearFilter) }
    static var opensMenu: String { s(.opensMenu) }
    /// The search field's count: «3», or «200+» while more pages exist.
    static func gitFound(_ n: Int, more: Bool) -> String { f(more ? .gitFoundMore : .gitFound, Int32(clamping: n)) }
    // Diff tab
    static var diffBinary: String { s(.diffBinary) }
    static var diffImageBefore: String { s(.diffImageBefore) }
    static var diffImageAfter: String { s(.diffImageAfter) }
    static var diffViewed: String { s(.diffViewed) }
    static var diffMarkViewed: String { s(.diffMarkViewed) }
    static var diffUnmarkViewed: String { s(.diffUnmarkViewed) }
    /// «просмотрено 3» over the Changes list; the total is the segment's count (HD-106).
    static func changesViewed(_ n: Int) -> String { f(.changesViewed, n) }
    static func changesViewedOf(_ n: Int, _ total: Int) -> String { f(.changesViewedOf, n, total) }
    static var diffPreview: String { s(.diffPreview) }
    static var renderCode: String { s(.renderCode) }
    static var diffPreviewHelp: String { s(.diffPreviewHelp) }
    static var diffPreviewFailed: String { s(.diffPreviewFailed) }
    static var editorLargeReadOnly: String { s(.editorLargeReadOnly) }
    static func editorTooLarge(_ bytes: Int64) -> String {
        f(.editorTooLarge, ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
    }
    static var editorSpecialFile: String { s(.editorSpecialFile) }
    static var editorBinary: String { s(.editorBinary) }
    static var editorMediaUnplayable: String { s(.editorMediaUnplayable) }
    static var editorDocumentUnshowable: String { s(.editorDocumentUnshowable) }
    static var editorOpenInApp: String { s(.editorOpenInApp) }
    static var pageTitle: String { s(.pageTitle) }
    static var pageBack: String { s(.pageBack) }
    static var pageReload: String { s(.pageReload) }
    static var pageOpenInBrowser: String { s(.pageOpenInBrowser) }
    static var pagePreviewHelp: String { s(.pagePreviewHelp) }
    static func pageUnreachable(_ a: String) -> String { f(.pageUnreachable, a) }
    static func pageWaiting(_ a: String) -> String { f(.pageWaiting, a) }
    static func pageExternal(_ a: String) -> String { f(.pageExternal, a) }
    static var pageCrashed: String { s(.pageCrashed) }
    static var pageDownload: String { s(.pageDownload) }
    static var editorMissing: String { s(.editorMissing) }
    static func editorReadFailed(_ message: String) -> String { f(.editorReadFailed, message) }
    static func editorSaveFailed(_ message: String) -> String { f(.editorSaveFailed, message) }
    static var editorConflict: String { s(.editorConflict) }
    static var editorGone: String { s(.editorGone) }
    static var editorReload: String { s(.editorReload) }
    static var editorKeepMine: String { s(.editorKeepMine) }
    static func editorUnsavedTitle(_ name: String) -> String { f(.editorUnsavedTitle, name) }
    static var editorUnsavedInfo: String { s(.editorUnsavedInfo) }
    static var editorDontSave: String { s(.editorDontSave) }
    static var diffInline: String { s(.diffInline) }
    static var diffSideBySide: String { s(.diffSideBySide) }
    static var diffWrap: String { s(.diffWrap) }
    static var diffNewFile: String { s(.diffNewFile) }
    static var diffDeletedFile: String { s(.diffDeletedFile) }
    static var diffOneSide: String { s(.diffOneSide) }
    static var diffInlineNarrow: String { s(.diffInlineNarrow) }
    static var diffNarrow: String { s(.diffNarrow) }
    static var revertFile: String { s(.revertFile) }
    static func revertTitle(_ a: String) -> String { f(.revertTitle, a) }
    static func revertInfoCounts(_ a: String) -> String { f(.revertInfoCounts, a) }
    static var revertInfoEdits: String { s(.revertInfoEdits) }
    static var revertInfoNew: String { s(.revertInfoNew) }
    static var revertInfoDeleted: String { s(.revertInfoDeleted) }
    static var revertInfoRenamed: String { s(.revertInfoRenamed) }
    static var revertButton: String { s(.revertButton) }
    static func revertDone(_ a: String) -> String { f(.revertDone, a) }
    static var revertUndo: String { s(.revertUndo) }
    static var revertRemote: String { s(.revertRemote) }
    static func revertUnsavedTitle(_ a: String) -> String { f(.revertUnsavedTitle, a) }
    static var revertUnsavedInfo: String { s(.revertUnsavedInfo) }
    static func revertFailed(_ a: String) -> String { f(.revertFailed, a) }
    static func revertUndoFailed(_ a: String) -> String { f(.revertUndoFailed, a) }
    static var revertNotAFile: String { s(.revertNotAFile) }
    static var revertNothing: String { s(.revertNothing) }
    static var revertDiffHelp: String { s(.revertDiffHelp) }
    static var revertUndoChanged: String { s(.revertUndoChanged) }
    static var revertSnapshotKept: String { s(.revertSnapshotKept) }
    static var revertChangedMeanwhile: String { s(.revertChangedMeanwhile) }
    static var editorMinimap: String { s(.editorMinimap) }
    /// The editor's context menu (HD-081), handed to the page by key.
    static var editorMenu: [String: String] {
        ["definition": s(.editorMenuDefinition), "references": s(.editorMenuReferences), "rename": s(.editorMenuRename),
         "format": s(.editorMenuFormat), "comment": s(.editorMenuComment), "cut": s(.editorMenuCut),
         "copy": s(.editorMenuCopy), "paste": s(.editorMenuPaste), "renameRefused": s(.editorRenameRefused),
         "sendLines": s(.editorMenuSendLines)]
    }
    static var sheetOpenQuit: String { s(.sheetOpenQuit) }
    static var sheetOpenQuitInfo: String { s(.sheetOpenQuitInfo) }
    static func editorUnsavedQuit(_ n: Int) -> String { f(.editorUnsavedQuit, Int32(clamping: n)) }
    static var editorDependencyReadOnly: String { s(.editorDependencyReadOnly) }
    static var editorRenameOtherFiles: String { s(.editorRenameOtherFiles) }
    static var editorRenameRefused: String { s(.editorRenameRefused) }
    static var editorRainbowTitle: String { s(.editorRainbowTitle) }
    static var editorTodoTitle: String { s(.editorTodoTitle) }
    static func tsReady(_ version: String) -> String { f(.tsReady, version) }
    static func tsLoading(_ version: String) -> String { f(.tsLoading, version) }
    static var tsStopped: String { s(.tsStopped) }
    static var tsNoTypeScript: String { s(.tsNoTypeScript) }
    static var tsNoNode: String { s(.tsNoNode) }
    static var tsNotConnected: String { s(.tsNotConnected) }
    static func tsTooltip(_ tsserver: String, _ node: String) -> String { f(.tsTooltip, tsserver, node) }
    static var tsUnavailableTip: String { s(.tsUnavailableTip) }
    static func lspLoading(_ server: String) -> String { f(.lspLoading, server) }
    static func lspStopped(_ server: String) -> String { f(.lspStopped, server) }
    static func lspMissing(_ language: String) -> String { f(.lspMissing, language) }
    static func lspMissingTip(_ servers: String) -> String { f(.lspMissingTip, servers) }
    static func lspTooltip(_ executable: String) -> String { f(.lspTooltip, executable) }
    static var lspSection: String { s(.lspSection) }
    static func lspInstalledFrom(_ a: String) -> String { f(.lspInstalledFrom, a) }
    static var lspNotInstalled: String { s(.lspNotInstalled) }
    static var lspFromProject: String { s(.lspFromProject) }
    static var lspSourceProject: String { s(.lspSourceProject) }
    static var lspTsDetail: String { s(.lspTsDetail) }
    static var lspNeedsXcode: String { s(.lspNeedsXcode) }
    static var lspXcodeTip: String { s(.lspXcodeTip) }
    static var lspNeedsNode: String { s(.lspNeedsNode) }
    static var lspNeedsGo: String { s(.lspNeedsGo) }
    static var lspDownload: String { s(.lspDownload) }
    static func lspDownloadTip(_ a: String, _ b: String) -> String { f(.lspDownloadTip, a, b) }
    static var lspRemove: String { s(.lspRemove) }
    static var lspRetry: String { s(.lspRetry) }
    static func lspDownloading(_ n: Int) -> String { f(.lspDownloading, Int32(clamping: n)) }
    static var lspInstalling: String { s(.lspInstalling) }
    static func lspToolFailed(_ n: Int) -> String { f(.lspToolFailed, Int32(clamping: n)) }
    static var lspNoAsset: String { s(.lspNoAsset) }
    static func lspDownloadFailed(_ a: String) -> String { f(.lspDownloadFailed, a) }
    static var lspNotOwned: String { s(.lspNotOwned) }
    static var lspNoExecutable: String { s(.lspNoExecutable) }
    static var lspNotExecutable: String { s(.lspNotExecutable) }
    static var downloadTooLarge: String { s(.downloadTooLarge) }
    static func diffTooLarge(_ n: Int) -> String { f(.diffTooLarge, Int32(clamping: n)) }
    static func diffModeChange(_ old: String, _ new: String) -> String { f(.diffModeChange, old, new) }
    static func diffRenamedFrom(_ path: String) -> String { f(.diffRenamedFrom, path) }
    static var diffNotChanged: String { s(.diffNotChanged) }
    static var diffNotAFile: String { s(.diffNotAFile) }
    static var diffTabHelp: String { s(.diffTabHelp) }
    static var diffNoChanges: String { s(.diffNoChanges) }
    static func diffChangeCounter(_ index: Int, _ count: Int) -> String { f(.diffChangeCounter, index, count) }
    static var diffPrevChange: String { s(.diffPrevChange) }
    static var diffNextChange: String { s(.diffNextChange) }
    static var terminalFindPlaceholder: String { s(.terminalFindPlaceholder) }
    /// «3 из 12»; `selected` «–» while no match is picked yet.
    static func terminalFindCounter(_ selected: String, _ total: Int) -> String { f(.terminalFindCounter, selected, total) }
    static var terminalFindNone: String { s(.terminalFindNone) }
    static var terminalFindUp: String { s(.terminalFindUp) }
    static var terminalFindDown: String { s(.terminalFindDown) }
    static var terminalFindClose: String { s(.terminalFindClose) }

    // SSH hosts, remote project and server sheets
    static var integrationNotInstalled: String { s(.integrationNotInstalled) }
    static func hostPausedBar(_ host: String) -> String { f(.hostPausedBar, host) }
    static var integrationShortInstalled: String { s(.integrationShortInstalled) }
    static var integrationShortOutdated: String { s(.integrationShortOutdated) }
    static var removeEllipsis: String { s(.removeEllipsis) }
    static var addLocalProject: String { s(.addLocalProject) }
    static var addRemoteProject: String { s(.addRemoteProject) }
    static var hostConnected: String { s(.hostConnected) }
    static var hostConnecting: String { s(.hostConnecting) }
    static var hostReconnecting: String { s(.hostReconnecting) }
    static var hostUnreachable: String { s(.hostUnreachable) }
    static var hostDisconnected: String { s(.hostDisconnected) }
    static var hostPaused: String { s(.hostPaused) }
    static var reconnect: String { s(.reconnect) }
    static var checkServer: String { s(.checkServer) }
    static var disconnect: String { s(.disconnect) }
    static var remoteProjectTitle: String { s(.remoteProjectTitle) }
    static var hostLabel: String { s(.hostLabel) }
    static var pathLabel: String { s(.pathLabel) }
    static var hostPlaceholder: String { s(.hostPlaceholder) }
    static var hostInvalid: String { s(.hostInvalid) }
    static var remotePathPlaceholder: String { s(.remotePathPlaceholder) }
    static var installCancelLocked: String { s(.installCancelLocked) }
    static var connect: String { s(.connect) }
    static var add: String { s(.add) }
    static var remotePathMissing: String { s(.remotePathMissing) }
    static func serverTitle(_ arg: String) -> String { f(.serverTitle, arg) }
    static func toolFound(_ arg: String) -> String { f(.toolFound, arg) }
    static var toolMissing: String { s(.toolMissing) }
    static var toolOptional: String { s(.toolOptional) }
    static func toolOutdated(_ arg: String) -> String { f(.toolOutdated, arg) }
    static var socketClient: String { s(.socketClient) }
    static var installPlanTitle: String { s(.installPlanTitle) }
    static var install: String { s(.install) }
    static func installManual(_ arg: String) -> String { f(.installManual, arg) }
    static var allInstalled: String { s(.allInstalled) }
    static var sudoHint: String { s(.sudoHint) }
    static var noStatusClient: String { s(.noStatusClient) }
    static var forwardFailed: String { s(.forwardFailed) }
    static var forwardLate: String { s(.forwardLate) }
    static var serverHooksMissing: String { s(.serverHooksMissing) }
    static func sshAuthFailed(_ arg: String) -> String { f(.sshAuthFailed, arg) }
    static var sshLoginTimedOut: String { s(.sshLoginTimedOut) }
    static func remoteIntegration(_ arg: String) -> String { f(.remoteIntegration, arg) }
    static func unsupportedShell(_ arg: String) -> String { f(.unsupportedShell, arg) }
    static func installFailed(_ code: Int32) -> String { f(.installFailed, code) }
    static var close: String { s(.close) }
    static func hostGaveUp(_ arg: String) -> String { f(.hostGaveUp, arg) }
    static var integrationNeedsRemote: String { s(.integrationNeedsRemote) }
    static var folderEmpty: String { s(.folderEmpty) }
    static var noGitFiles: String { s(.noGitFiles) }
    static var optionalToolsLabel: String { s(.optionalToolsLabel) }
    // «<host> · терминал» (HD-064)
    static var connectToHost: String { s(.connectToHost) }
    static var connectHostTitle: String { s(.connectHostTitle) }
    static var openTerminal: String { s(.openTerminal) }
    static var closeTerminal: String { s(.closeTerminal) }
    static func hostTerminal(_ host: String) -> String { f(.hostTerminal, host) }
    static var plainSSHHint: String { s(.plainSSHHint) }

    public static var ok: String { s(.ok) }
    static func exitStatus(_ code: Int32) -> String { f(.exitStatus, code) }

    // ⌘P quick open / ⇧⌘P command palette
    static var paletteSearch: String { s(.paletteSearch) }
    static var paletteEmpty: String { s(.paletteEmpty) }
    static var paletteLoading: String { s(.paletteLoading) }
    static var paletteNoCommand: String { s(.paletteNoCommand) }
    static var paletteNoFolder: String { s(.paletteNoFolder) }
    static func palettePathBlocked(_ block: PalettePathBlock) -> String {
        switch block {
        case .noSession: s(.palettePathNoSession)
        case .remote: s(.palettePathRemote)
        }
    }
    static func paletteMode(_ mode: PaletteMode) -> String {
        switch mode {
        case .quick: s(.paletteModeQuick)
        case .commands: s(.paletteModeCommands)
        case .path: s(.paletteModePath)
        }
    }
    static func paletteHint(_ mode: PaletteMode) -> String {
        switch mode {
        case .quick: s(.paletteHintQuick)
        case .commands: s(.paletteHintCommands)
        case .path: s(.paletteHintPath)
        }
    }
    static func paletteSection(_ kind: PaletteItem.Kind) -> String {
        switch kind {
        case .task: s(.paletteTasks)
        case .file: s(.paletteFiles)
        case .command: s(.paletteCommands)
        case .path: s(.paletteFiles)
        }
    }
    /// Palette title of a menu command (`paletteCommands`); the menus' own wording where there is one (en: Title Case).
    static func command(_ sc: Shortcut) -> String {
        switch sc {
        case .newTask: newTask
        case .newTaskSheet: newTaskSheet
        case .newFreeChat: newFreeChat
        case .newSubSession: newSubChat
        case .addProject: addProject
        case .newTab: s(.cmdNewTab)
        case .closeTab: s(.cmdCloseTab)
        case .splitRight: s(.splitRight)
        case .splitDown: s(.splitDown)
        case .archiveTask: s(.cmdArchiveTask)
        case .rename: rename
        case .prevTask: s(.cmdPrevTask)
        case .nextTask: s(.cmdNextTask)
        case .prevTab: s(.cmdPrevTab)
        case .nextTab: s(.cmdNextTab)
        case .toggleSidebar: s(.cmdToggleSidebar)
        case .toggleInspector: s(.cmdToggleInspector)
        case .chatOnly: s(.cmdChatOnly)
        case .inspectorFiles: s(.cmdShowFiles)
        case .inspectorChanges: s(.cmdShowChanges)
        case .inspectorGit: showGit
        case .toggleDrawer: s(.drawerToggle)
        case .limits: s(.cmdLimits)
        case .revealInFinder: s(.revealInFinder)
        case .copyPath: s(.copyPath)
        case .settings: settings
        case .quickOpen: s(.cmdQuickOpen)
        case .commandPalette: s(.cmdCommandPalette)
        case .attentionFilter: s(.allWaiting)
        case .nextAttention: s(.cmdNextAttention)
        case .nextWorking: s(.cmdNextWorking)
        case .keepScreenOn: s(.cmdKeepScreenOn)
        case .runAction: s(.cmdRunAction)
        case .sessions: sessionsTitle
        case .findInFiles: s(.cmdFindInFiles)
        case .shortcuts: s(.cmdShortcuts)
        case .chatsTab: s(.sectionChats)
        case .prevProject: s(.cmdPrevProject)
        case .nextProject: s(.cmdNextProject)
        case .allProjects: allProjects
        case .tab(let n), .projectTab(let n): "\(n)"
        case .focusSplit: ""
        }
    }
}

/// The menu bar and the cheatsheet (HD-161).
extension L10n {
    static var menuWindow: String { s(.menuWindow) }
    static var menuHelp: String { s(.menuHelp) }
    static var menuMinimize: String { s(.menuMinimize) }
    static var menuZoom: String { s(.menuZoom) }
    static var menuFullScreen: String { s(.menuFullScreen) }
    static var menuBringAllToFront: String { s(.menuBringAllToFront) }
    static var shortcutsSearch: String { s(.shortcutsSearch) }
    static var shortcutsNothing: String { s(.shortcutsNothing) }
    static var shortcutsTabs: String { s(.shortcutsTabs) }
    static var shortcutsDone: String { s(.shortcutsDone) }

    static func shortcutGroup(_ group: ShortcutGroup) -> String {
        switch group {
        case .app: "Hangar"
        case .chat: s(.menuChat)
        case .tab: s(.menuTab)
        case .view: s(.menuView)
        case .help: s(.menuHelp)
        }
    }

    /// The submenu a section of the table becomes (tabs 1…9, split focus); nil for plain items.
    static func shortcutSubmenu(_ section: [Shortcut]) -> String? {
        switch section.first {
        case .tab: s(.menuGoToTab)
        case .projectTab: s(.menuGoToProject)
        case .focusSplit: s(.menuFocusPane)
        default: nil
        }
    }

    /// A menu item's title; in the cheatsheet a split-focus line names its submenu too.
    static func shortcutMenuTitle(_ sc: Shortcut, inCheatsheet: Bool = false) -> String {
        switch sc {
        case .tab(let n): return f(.menuTabNumber, Int32(n))
        case .projectTab(let n): return f(.menuProjectNumber, Int32(n))
        case .focusSplit(let d):
            let side = switch d {
            case .left: s(.paneLeft)
            case .right: s(.paneRight)
            case .up: s(.paneAbove)
            case .down: s(.paneBelow)
            }
            return inCheatsheet ? s(.menuFocusPane) + ": " + side.lowercased() : side
        default: return command(sc)
        }
    }
}

/// Project tabs of the window bar (HD-184).
extension L10n {
    static var chatsTabHelp: String { s(.chatsTabHelp) }
    static var serversTabHelp: String { s(.serversTabHelp) }
    static var freeChatsHint: String { s(.freeChatsHint) }
    static var emptyServers: String { s(.emptyServers) }
    static var closeProjectTab: String { s(.closeProjectTab) }
    static var closeProjectTabHelp: String { s(.closeProjectTabHelp) }
    static var allProjects: String { s(.allProjects) }
    static func projectsUnseen(_ n: Int) -> String { f(.projectsUnseen, Int32(clamping: n)) }
    static var findProject: String { s(.findProject) }
    static var projectsUrgent: String { s(.projectsUrgent) }
    static var projectsRest: String { s(.projectsRest) }
    static var projectsClosed: String { s(.projectsClosed) }
    static var projectIsOpen: String { s(.projectIsOpen) }
    static var shortcutsProjects: String { s(.shortcutsProjects) }
}

/// Chats without a project.
extension L10n {
    static var sectionChats: String { s(.sectionChats) }
    static var newFreeChat: String { s(.newFreeChat) }
    static func allFreeChats(_ n: Int) -> String { f(.allFreeChats, n) }
    static var noProject: String { s(.noProject) }
    static var removeFreeChatButton: String { s(.removeFreeChatButton) }
    /// A folded parent's row end: «2 подчата · 1 работает» (the second part only while some work).
    static func subChatsCounter(_ n: Int, working: Int) -> String {
        count(n, .subChatsOne, .subChatsFew, .subChatsMany) + (working > 0 ? " · " + f(.subChatsWorking, Int32(clamping: working)) : "")
    }
    /// «1 подчат ждёт», «2 подчата ждут» at a folded parent's end.
    static func subChatsWaiting(_ n: Int) -> String { count(n, .subChatsWaitingOne, .subChatsWaitingFew, .subChatsWaitingMany) }
    static var subChatLimit: String { s(.subChatLimit) }
    static var subChatError: String { s(.subChatError) }
    static var subChatsShow: String { s(.subChatsShow) }
    /// «2 субагента работают» under a chat: the running ones only (spec agent-subagents §4, HD-149).
    static func subagentsCounter(_ running: Int) -> String {
        count(running, .subagentsWorkingOne, .subagentsWorkingFew, .subagentsWorkingMany)
    }
    /// «1 субагент в фоне» after what it does (HD-206).
    static func subagentsBehind(_ n: Int) -> String { count(n, .subagentsBehindOne, .subagentsBehindFew, .subagentsBehindMany) }
    /// «в фоне: 2 субагента, 1 команда, 1 по расписанию» under a chat whose agent answered (HD-190).
    static func backgroundLine(subagents: Int, _ w: BackgroundWork) -> String {
        var parts: [String] = []
        if subagents > 0 { parts.append(subagentCount(subagents)) }
        if w.commands > 0 { parts.append(count(w.commands, .backgroundCommandOne, .backgroundCommandFew, .backgroundCommandMany)) }
        if w.others > 0 { parts.append(count(w.others, .backgroundProcessOne, .backgroundProcessFew, .backgroundProcessMany)) }
        if w.scheduled > 0 { parts.append(f(.backgroundScheduled, w.scheduled)) }
        return f(.backgroundLine, parts.joined(separator: ", "))
    }

    // MARK: A chat's row (HD-204)

    static var rowAsksPermission: String { s(.rowAsksPermission) }
    static var rowAsks: String { s(.rowAsks) }
    static var rowFailed: String { s(.rowFailed) }
    static var rowLimit: String { s(.rowLimit) }
    static func rowLimitUntil(_ clock: String) -> String { f(.rowLimitUntil, clock) }
    static var rowLimitWas: String { s(.rowLimitWas) }
    static var rowWorking: String { s(.rowWorking) }
    static var rowDone: String { s(.rowDone) }
    static var rowInterrupted: String { s(.rowInterrupted) }
    static var rowSetupFailed: String { s(.rowSetupFailed) }
    static var rowErrorUnknown: String { s(.rowErrorUnknown) }
    /// Out of sight (HD-191): why nothing is known, else what it was at last; the tooltip and the server's row have the rest.
    static func rowUnknown(_ status: LeafStatus, _ unheard: AppState.Unheard?) -> String {
        switch status.lost?.reason {
        case _ where unheard == .deaf: s(.rowUnknownDeaf)
        case .relaunch: s(unheard == .noConnection ? .rowUnknownNoConnection : .rowUnknownRelaunched)
        case .noAnswer: s(.rowUnknownSilent)
        default:
            switch status.lastKnown {
            case .working: s(.rowUnknownWorked)
            case .waiting: s(status.attention?.reason == .permission ? .rowUnknownPermission : .rowUnknownQuestion)
            default: s(.rowUnknown)
            }
        }
    }
    /// The last finished action, so in the past tense: during a long command nothing says what runs.
    static func step(_ step: AgentStep) -> String {
        switch step.kind {
        case .edit: step.detail.map { f(.stepEdit, $0) } ?? s(.stepEditAny)
        case .read: step.detail.map { f(.stepRead, $0) } ?? s(.stepReadAny)
        case .command: step.detail.map { f(.stepCommand, $0) } ?? s(.stepCommandAny)
        case .search: s(.stepSearch)
        case .web: s(.stepWeb)
        case .other: s(.rowWorking)
        }
    }
    /// StopFailure's `error`; nil — `unknown` or a new one.
    static func agentError(_ code: String) -> String? {
        let key: Key? = switch code {
        case "server_error": .agentErrorServer
        case "authentication_failed": .agentErrorLogin
        case "oauth_org_not_allowed": .agentErrorOrg
        case "account_on_hold": .agentErrorHold
        case "billing_error": .agentErrorBilling
        case "invalid_request": .agentErrorRequest
        case "model_not_found": .agentErrorModel
        case "max_output_tokens": .agentErrorTokens
        case "cloud_credential_error": .agentErrorCloud
        default: nil
        }
        return key.map { s($0) }
    }
    /// The text of an agent's error: without one it is the code. A single word of code letters is a code Hangar does not know.
    static func agentErrorText(_ text: String) -> String? {
        agentError(text) ?? (text.wholeMatch(of: /[A-Za-z0-9_\-]+/) == nil ? nil : rowErrorUnknown)
    }
    static var archiveRow: String { s(.archiveRow) }
    static func archiveAll(_ n: Int) -> String { f(.archiveAll, n) }
    static var archiveReturn: String { s(.archiveReturn) }
    static var archiveReturning: String { s(.archiveReturning) }
    static var waitingHere: String { s(.waitingHere) }
    static var archiveShow: String { s(.archiveShow) }
    static var archiveHide: String { s(.archiveHide) }
    static var subagentProgress: String { s(.subagentProgress) }
    static var subagentRemove: String { s(.subagentRemove) }
    static var subagentRemoveAll: String { s(.subagentRemoveAll) }
    static var subagentRemoveHelp: String { s(.subagentRemoveHelp) }
    static var subagentsShow: String { s(.subagentsShow) }
    static var subagentsHide: String { s(.subagentsHide) }
    static func subagentState(_ state: Subagent.State) -> String {
        switch state {
        case .running: s(.subagentRunning)
        case .done: s(.subagentDone)
        case .failed: s(.subagentFailed)
        }
    }
    /// Minutes, never seconds: recomputed on redraw only (no timer), so a second count would stand still.
    static func subagentElapsed(_ seconds: TimeInterval) -> String {
        let m = Int(max(seconds, 0) / 60)
        if m < 1 { return s(.subagentUnderMinute) }
        return m < 60 ? f(.subagentMinutes, Int32(m)) : f(.subagentHours, Int32(m / 60), Int32(m % 60))
    }
    static var subagentPrompt: String { s(.subagentPrompt) }
    static var subagentReport: String { s(.subagentReport) }
    static var subagentRemoteNote: String { s(.subagentRemoteNote) }
    static var subagentPendingNote: String { s(.subagentPendingNote) }
    static var subagentUnavailableNote: String { s(.subagentUnavailableNote) }
    static var subagentPanelTitle: String { s(.subagentPanelTitle) }
    static var subagentPanelClose: String { s(.subagentPanelClose) }
    /// Accessibility / tooltip: «Implement Task 2.2, Explore, работает, 3 мин».
    static func subagentRow(_ title: String, _ type: String, _ state: String, _ elapsed: String) -> String {
        f(.subagentRow, title, type, state, elapsed)
    }
    static var subChatsHide: String { s(.subChatsHide) }
    static var subChatDone: String { s(.subChatDone) }
    static var newSubChat: String { s(.newSubChat) }
    static func newSubChatTitle(_ parent: String) -> String { f(.newSubChatTitle, parent) }
    static var subChatTask: String { s(.subChatTask) }
    static var subChatTaskPlaceholder: String { s(.subChatTaskPlaceholder) }
    static var subChatAgent: String { s(.subChatAgent) }
    static var subChatWhereSame: String { s(.subChatWhereSame) }
    static var subChatHint: String { s(.subChatHint) }
    static var subChatWhereSameHint: String { s(.subChatWhereSameHint) }
    static var newTaskProjectHelp: String { s(.newTaskProjectHelp) }
    static var remoteFoldersHelp: String { s(.remoteFoldersHelp) }
    // «Ветка копии» names an existing branch (HD-169).
    static var existingBranchesHelp: String { s(.existingBranchesHelp) }
    static var existingBranch: String { s(.existingBranch) }
    static var existingLocalBranch: String { s(.existingLocalBranch) }
    static func existingBranchTracksHelp(_ upstream: String) -> String { f(.existingBranchTracksHelp, upstream) }
    static var remoteFoldersNeedConnect: String { s(.remoteFoldersNeedConnect) }
    static var remoteFoldersNone: String { s(.remoteFoldersNone) }
    static var remoteFoldersFailed: String { s(.remoteFoldersFailed) }
    static var subChatNeedsTask: String { s(.subChatNeedsTask) }
    static var subChatStart: String { s(.subChatStart) }
    static var subChatFailed: String { s(.subChatFailed) }
    static var actionNotRunning: String { s(.actionNotRunning) }
    static var actionRunHint: String { s(.actionRunHint) }
    static var actionFinished: String { s(.actionFinished) }
    static var actionStopped: String { s(.actionStopped) }
    static func actionRun(_ value: String) -> String { f(.actionRun, value) }
    static var actionsMenuHelp: String { s(.actionsMenuHelp) }
    static func actionStop(_ value: String) -> String { f(.actionStop, value) }
    static var actionsEdit: String { s(.actionsEdit) }
    static var actionRunningNote: String { s(.actionRunningNote) }
    static func actionPalette(_ value: String) -> String { f(.actionPalette, value) }
    static var cmdRunAction: String { s(.cmdRunAction) }
    static func actionConfirmTitle(_ value: String) -> String { f(.actionConfirmTitle, value) }
    static func actionConfirmInfo(_ value: String) -> String { f(.actionConfirmInfo, value) }
    static var actionConfirmButton: String { s(.actionConfirmButton) }
    static var sectionActions: String { s(.sectionActions) }
    static var actionName: String { s(.actionName) }
    static var actionCommand: String { s(.actionCommand) }
    static var actionRestart: String { s(.actionRestart) }
    static var actionRestartHelp: String { s(.actionRestartHelp) }
    static var actionRemove: String { s(.actionRemove) }
    static var actionAdd: String { s(.actionAdd) }
    static var actionFromRepo: String { s(.actionFromRepo) }
    static var actionFromRepoHelp: String { s(.actionFromRepoHelp) }
    static var actionsHint: String { s(.actionsHint) }
    static func actionIncomplete(_ n: Int) -> String { f(.actionIncomplete, n) }
    static func actionNeedsName(_ n: Int) -> String { f(.actionNeedsName, n) }
    static func actionNeedsCommand(_ name: String) -> String { f(.actionNeedsCommand, name) }
    static func actionDuplicate(_ value: String) -> String { f(.actionDuplicate, value) }
    static func actionNotStarted(_ value: String) -> String { f(.actionNotStarted, value) }
    static func actionFolderMissing(_ value: String) -> String { f(.actionFolderMissing, value) }
    static var actionFolder: String { s(.actionFolder) }
    static var actionFolderPlaceholder: String { s(.actionFolderPlaceholder) }
    static var actionFolderHelp: String { s(.actionFolderHelp) }
    static func actionFolderInvalid(_ name: String) -> String { f(.actionFolderInvalid, name) }
    static var actionMoveUp: String { s(.actionMoveUp) }
    static var actionMoveDown: String { s(.actionMoveDown) }
    static var actionEditOwn: String { s(.actionEditOwn) }
    static var actionHide: String { s(.actionHide) }
    static var actionShow: String { s(.actionShow) }
    static var actionHiddenNote: String { s(.actionHiddenNote) }
    static var actionBlank: String { s(.actionBlank) }
    static var actionSearch: String { s(.actionSearch) }
    static var actionDiscovering: String { s(.actionDiscovering) }
    static var actionNoSuggestions: String { s(.actionNoSuggestions) }
    static var actionRootGroup: String { s(.actionRootGroup) }
    static var actionRowMenu: String { s(.actionRowMenu) }
    static var removeFromList: String { s(.removeFromList) }
    static func removeFreeChatConfirm(_ name: String) -> String { f(.removeFreeChatConfirm, name) }
    static var removeFreeChatInfo: String { f(.removeFreeChatInfo, Shortcut.sessions.label) }
    static var freeChatsScope: String { s(.freeChatsScope) }
    static var freeChatsSearch: String { s(.freeChatsSearch) }
    static var freeChatsEmpty: String { s(.freeChatsEmpty) }
    static var today: String { s(.today) }
    static var freeTimeNow: String { s(.freeTimeNow) }
    static func freeTimeMinutes(_ n: Int) -> String { f(.freeTimeMinutes, n) }
    static func freeTimeHours(_ n: Int) -> String { f(.freeTimeHours, n) }
}

// MARK: «Файлы»: file operations (HD-175)

extension L10n {
    static func explorerItems(_ n: Int) -> String { count(n, .explorerItemsOne, .explorerItemsFew, .explorerItemsMany) }
    static var explorerNewFile: String { s(.explorerNewFile) }
    static var explorerNewFolder: String { s(.explorerNewFolder) }
    static var explorerCollapseAll: String { s(.explorerCollapseAll) }
    static var explorerTerminal: String { s(.explorerTerminal) }
    static var explorerDuplicate: String { s(.explorerDuplicate) }
    static var explorerDelete: String { s(.explorerDelete) }
    static func explorerDeleteTitle(_ a: String) -> String { f(.explorerDeleteTitle, a) }
    static func explorerDeleteManyTitle(_ a: String) -> String { f(.explorerDeleteManyTitle, a) }
    static var explorerDeleteInfo: String { s(.explorerDeleteInfo) }
    static func explorerDeleteUnsaved(_ a: String) -> String { f(.explorerDeleteUnsaved, a) }
    static var explorerDeleteButton: String { s(.explorerDeleteButton) }
    static func explorerDeleted(_ a: String) -> String { f(.explorerDeleted, a) }
    static func explorerReplaceTitle(_ a: String) -> String { f(.explorerReplaceTitle, a) }
    static func explorerReplaceManyTitle(_ a: String) -> String { f(.explorerReplaceManyTitle, a) }
    static func explorerReplaceInfo(_ a: String) -> String { f(.explorerReplaceInfo, a) }
    static var explorerReplaceButton: String { s(.explorerReplaceButton) }
    static func explorerDiffUnsaved(_ a: String) -> String { f(.explorerDiffUnsaved, a) }
    static func explorerHidden(_ a: String) -> String { f(.explorerHidden, a) }
    static var explorerErrEmpty: String { s(.explorerErrEmpty) }
    static func explorerErrName(_ a: String) -> String { f(.explorerErrName, a) }
    static func explorerErrOutside(_ a: String) -> String { f(.explorerErrOutside, a) }
    static func explorerErrProtected(_ a: String) -> String { f(.explorerErrProtected, a) }
    static func explorerErrMissing(_ a: String) -> String { f(.explorerErrMissing, a) }
    static func explorerErrNotFolder(_ a: String) -> String { f(.explorerErrNotFolder, a) }
    static func explorerErrExists(_ a: String) -> String { f(.explorerErrExists, a) }
    static func explorerErrSameNames(_ a: String) -> String { f(.explorerErrSameNames, a) }
    static func explorerErrIntoItself(_ a: String) -> String { f(.explorerErrIntoItself, a) }
    static func explorerErrContains(_ a: String) -> String { f(.explorerErrContains, a) }
    static func explorerErrChanged(_ a: String) -> String { f(.explorerErrChanged, a) }
    static func explorerErrStillInTrash(_ a: String) -> String { f(.explorerErrStillInTrash, a) }
    static func explorerErrSystem(_ a: String) -> String { f(.explorerErrSystem, a) }
}
