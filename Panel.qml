import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// Todoist task list popup. Owns every bit of state BarWidget.qml reads back
// (apiToken, taskCount) plus the curl processes that talk to the Todoist API
// (https://developer.todoist.com/api/v1/) and the local settings file that
// holds the personal API token.
Panel {
  id: root
  moduleName: "io.github.aryan-techie.todoist"
  ipcTarget: "io.github.aryan-techie.todoist"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null
  readonly property var barIdentity: hostWidget || root

  readonly property string apiBase: "https://api.todoist.com/api/v1"
  readonly property string homeDir: Quickshell.env("HOME")
  readonly property string pluginDir: homeDir + "/.config/omarchy/plugins/io.github.aryan-techie.todoist"
  readonly property string stateDir: homeDir + "/.local/state/omarchy/io.github.aryan-techie.todoist"
  readonly property string settingsPath: stateDir + "/settings.json"

  property string apiToken: ""
  property string filterQuery: "today | overdue"
  property bool showTaskMeta: true
  property bool showHeaderQuips: true
  property var projectsById: ({})
  // Projects in sidebar order (Model.orderedProjects) for the project
  // picker, All-view grouping, and quick-add preview.
  property var projects: []
  // "today" | "upcoming" | "inbox" | "all" | "project" | "custom" — the
  // four tabs, a project picked from the project picker (g / #), plus
  // whatever the free-form filter field in Settings last applied.
  property string quickView: "today"
  property string projectFilterId: ""
  property string projectFilterName: ""
  property bool settingsLoaded: false
  property bool settingsView: true
  // Gives keyboard nav a sensible starting point regardless of how Settings
  // was entered/left (gear click, "p", or the initial open-with-no-token
  // case) — without this, Tab/arrows in a freshly opened Settings would
  // have nothing focused to step from.
  onSettingsViewChanged: {
    if (!root.opened) return
    Qt.callLater(function() {
      if (!root.opened) return
      if (root.settingsView) {
        // Always start scrolled to the top — the Flickable is shared with
        // the task list, so a deep scroll position from a long task list
        // would otherwise carry over and land Settings mid-scroll.
        scroll.contentY = 0
        if (tokenField) tokenField.forceActiveFocus()
      } else {
        keyCatcher.forceActiveFocus()
      }
    })
  }

  property var tasks: []
  readonly property int taskCount: tasks.length
  onTasksChanged: {
    if (root.selectedTaskIndex >= root.tasks.length) root.selectedTaskIndex = root.tasks.length - 1
  }

  // Keyboard cursor over the task list. -1 = nothing selected yet;
  // taskCursorActive gates the row highlight so it only shows up once the
  // user has actually pressed an arrow key, not on every open.
  property int selectedTaskIndex: -1
  property bool taskCursorActive: false

  property string pendingDeleteTaskId: ""
  property string pendingDeleteTaskContent: ""

  // Tasks mid-completion: closed on the server already, but kept in the
  // list (struck through, dimmed) for a moment so the click reads as
  // "done", not "vanished".
  property var completingTaskIds: []
  property var pendingRemovalIds: []

  // Inline content editing. -1 = no row being edited.
  property int editingTaskIndex: -1
  property string editDraft: ""

  // Enter fires both returnRequested (open in browser) and activateRequested
  // (complete) back-to-back — this suppresses the completion half of that so
  // Enter only opens the browser; Space still completes on its own.
  property bool suppressNextActivate: false

  property bool helpOpen: false

  // ---- Transient status line ("Completed … · u to undo", "Moved to
  //      tomorrow"). Clears itself after a few seconds; the reschedule
  //      prompt (s) reuses it but stays until answered.
  property string statusText: ""
  function flashStatus(text) {
    root.statusText = text
    statusClearTimer.restart()
  }

  // Completed task ids, newest last, so u can reopen them in reverse
  // order. Capped; nobody undoes 20 completions back.
  property var undoStack: []

  // s on a selected task waits for one more key (t/m/w/n) to pick a date.
  property bool schedulePending: false

  // ---- Project picker (g / # to filter by project, m to move the
  //      selected task). One focused Item handles every key while open,
  //      same pattern as the help overlay, so no text field or Dropdown
  //      focus juggling is involved.
  property bool projectPickerOpen: false
  property string projectPickerMode: "filter"
  property string projectPickerQuery: ""
  property int projectPickerIndex: 0
  property string projectPickerTaskId: ""
  readonly property var projectPickerResults: Model.filterProjects(root.projects, root.projectPickerQuery)
  onProjectPickerOpenChanged: {
    if (root.projectPickerOpen) Qt.callLater(function() { projectPickerKeys.forceActiveFocus() })
    else Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  // Transient modes (picker, reschedule prompt, help) don't survive the
  // panel closing: reopening hands focus to keyCatcher, which would stay
  // blocked behind an overlay that no longer holds the keyboard.
  onOpenedChanged: {
    if (root.opened) return
    root.projectPickerOpen = false
    root.projectPickerTaskId = ""
    root.cancelSchedule()
    root.helpOpen = false
  }

  // Label names for the quick-add preview, fetched once when the field is
  // first focused (and again if it's been a while). Submitting still
  // fetches fresh labels, so a stale cache only affects the preview.
  property var labelNamesCache: []
  property real labelsFetchedAt: 0
  readonly property var quickAddPreviewParts: Model.quickAddPreview(root.quickAddText, root.projects, root.labelNamesCache)

  // Serialized task updates (edit title, priority, reschedule, move,
  // reopen): one curl at a time through updateProc, so rapid keypresses
  // never try to start a Process that's already running.
  property var mutationQueue: []
  // The help overlay has four separate close paths (Escape, background
  // click, "?" toggle, header button) — one handler here instead of
  // repeating the handoff at each site. Without it, closing the overlay
  // leaves its own key-catching Item with active focus and keyCatcher
  // never gets it back, so j/k/e/x etc. go dead until the panel reopens.
  onHelpOpenChanged: if (!root.helpOpen) Qt.callLater(function() { keyCatcher.forceActiveFocus() })

  // Fixed popup size, user-adjustable from Settings → Advanced. Deliberately
  // NOT derived from content (mainColumn.implicitHeight) — letting the
  // window grow/shrink with task count is what was causing content to
  // overflow past the card; a fixed size scrolls instead.
  property int panelWidth: 340
  property int panelHeight: 480

  property bool loading: false
  property string errorText: ""
  // Set when refresh() is called while a fetch is already in flight —
  // listProc's own exit handler starts one more fetch once it sees this,
  // so a triggering action never has its refresh silently dropped.
  property bool refreshPending: false
  // 0 = never synced. Set from listProc's own success path (not from
  // refresh() itself, which fires before the request completes) so the
  // header's SYNCED stat always reflects a real, landed response.
  property real lastSyncedAt: 0

  // ---- Bar count (Settings → Bar Count). A fixed choice independent of
  //      whichever tab the popup itself is showing — "hide" is the shipped
  //      default (icon-only bar pill). Kept separate from `quickView` on
  //      purpose: switching tabs while the popup is open must not change
  //      what the bar badge shows.
  property string barCountMode: "hide"
  property int barCountValue: 0

  property string tokenDraft: ""
  property string quickAddText: ""
  property bool quickAddSubmitting: false
  property var actionQueue: []

  // ---- Keyboard shortcut (Settings → Keyboard shortcut). Empty means no
  //      shortcut has been wired into ~/.config/hypr/bindings.lua yet.
  property string keybindCombo: ""
  property bool recordingKeybind: false
  property string pendingKeybindCombo: ""
  property string keybindRecordError: ""
  property string keybindApplyStatus: ""
  property string keybindApplyError: ""

  readonly property color contentForeground: bar ? bar.foreground : Commons.Color.foreground
  readonly property string contentFontFamily: bar ? bar.fontFamily : Style.font.family

  readonly property string quickViewLabel: root.quickView === "inbox" ? "INBOX"
    : root.quickView === "upcoming" ? "NEXT 7 DAYS"
    : root.quickView === "project" ? ("#" + root.projectFilterName).toUpperCase()
    : root.quickView === "all" ? "ALL TASKS"
    : root.quickView === "custom" ? "CUSTOM FILTER"
    : "TODAY & OVERDUE"

  // Short form for the header stats grid, where a narrow fixed column
  // (down to a 260px panel width, Settings → Advanced) has much less room
  // than the section-header use of quickViewLabel above.
  readonly property string quickViewShortLabel: root.quickView === "inbox" ? "INBOX"
    : root.quickView === "upcoming" ? "WEEK"
    : root.quickView === "project" ? ("#" + root.projectFilterName).toUpperCase()
    : root.quickView === "all" ? "ALL"
    : root.quickView === "custom" ? "CUSTOM"
    : "TODAY"

  readonly property string emptyStateMessage: root.quickView === "inbox" ? "Inbox is empty."
    : root.quickView === "upcoming" ? "Nothing in the next 7 days."
    : root.quickView === "project" ? "No tasks in this project."
    : root.quickView === "all" ? "No tasks yet."
    : root.quickView === "custom" ? "No tasks match this filter."
    : "Nothing due. You're clear."

  // ---- Overdue count. Computed across whatever's currently loaded in
  //      root.tasks regardless of view, so the header stats grid's OVERDUE
  //      cell means "overdue among what you're looking at" on every tab —
  //      not just Today. The OVERDUE/TODAY row-anchored section split below
  //      is still Today-only (taskSectionTitle gates that separately);
  //      root.tasks is already sorted by due date ascending (Model
  //      .sortedTasks), so every overdue task (due date < today) sorts
  //      before every task actually due today — the two groups are already
  //      contiguous there, no re-sort needed, just a row-anchored header
  //      wherever the group changes. Same "header attached to the first row
  //      of its group" pattern the built-in bluetooth panel uses for its
  //      Paired/Available sections.
  readonly property int overdueCount: {
    var n = 0
    for (var i = 0; i < root.tasks.length; i++) if (Model.taskIsOverdue(root.tasks[i])) n++
    return n
  }
  // Row-anchored sections: Overdue/Today on Today, one per day on
  // Upcoming, one per project on All (once project names are known).
  // Counts are tallied once per task-list change, not per row.
  readonly property bool viewHasSections: root.quickView === "today" || root.quickView === "upcoming"
    || (root.quickView === "all" && root.projects.length > 0)
  readonly property string todayIso: { root.tasks; return Model.todayIsoDate() }
  readonly property var sectionKeys: {
    var keys = []
    if (!root.viewHasSections) return keys
    for (var i = 0; i < root.tasks.length; i++) keys.push(Model.sectionKey(root.tasks[i], root.quickView, root.todayIso))
    return keys
  }
  readonly property var sectionCounts: {
    var counts = {}
    for (var i = 0; i < root.sectionKeys.length; i++) counts[root.sectionKeys[i]] = (counts[root.sectionKeys[i]] || 0) + 1
    return counts
  }

  function taskSectionTitle(index) {
    if (index < 0 || index >= root.sectionKeys.length) return ""
    var key = root.sectionKeys[index]
    if (key === "" || (index > 0 && root.sectionKeys[index - 1] === key)) return ""
    var label = key
    if (key.indexOf("P:") === 0) {
      var name = root.projectsById[key.substring(2)]
      label = name ? ("#" + name).toUpperCase() : "OTHER"
    }
    return label + " · " + root.sectionCounts[key]
  }

  // Stats grid shows whenever there's a token, we're not mid-settings, and
  // the very first fetch has landed — independent of the subtitle line
  // below (they used to be mutually exclusive; the Wi-Fi panel shows its
  // icon/title/subtitle *and* its stats grid together, always, so this
  // does too).
  readonly property bool headerStatsVisible: root.apiToken !== "" && !root.settingsView
    && !(root.loading && root.tasks.length === 0)

  // ---- Rotating header subtitle ("trail of fading text" — same mechanism
  //      as the built-in Wi-Fi panel's connection-phrase cycler). Three
  //      static messages cover the states where there's nothing to cycle
  //      through; otherwise a phrase list rotates on a timer (see the
  //      Timer + SequentialAnimation near the header UI below).
  readonly property var taskPhrases: [
    "Counting boxes", "Chasing deadlines", "Sorting priorities",
    "Clearing inbox", "Syncing lists", "Crossing off wins", "Hunting overdue",
  ]
  property int taskPhraseIndex: 0
  readonly property string taskPhrase: root.taskPhrases[root.taskPhraseIndex % root.taskPhrases.length]

  readonly property string headerMeta: {
    if (root.apiToken === "") return "NOT CONNECTED"
    if (root.settingsView) return "SETTINGS"
    if (root.loading && root.tasks.length === 0) return "LOADING…"
    return root.showHeaderQuips ? root.taskPhrase.toUpperCase() : ""
  }

  readonly property string syncedLabel: Model.formatRelativeTime(root.lastSyncedAt)

  readonly property string barCountModeLabel: root.barCountMode === "today" ? "today"
    : root.barCountMode === "inbox" ? "in Inbox"
    : root.barCountMode === "all" ? "total"
    : ""

  // ---- Lifecycle. Matches the clock/weather contract: open() refreshes
  //      before showing so the list is never more than one popup-open stale.
  function open() {
    if (root.apiToken !== "") refresh()
    root.controller.show()
    // Only steal focus into a text field when Settings needs the token
    // typed immediately. Otherwise leave focus on keyCatcher (its own
    // default via KeyboardPanel's focusTarget) so arrows/Tab/r/q work the
    // instant the panel opens, instead of being swallowed by quickAddField.
    if (root.settingsView) Qt.callLater(function() {
      if (root.opened && root.settingsView) tokenField.forceActiveFocus()
    })
  }

  function close() {
    root.controller.hide()
  }

  function toggle() {
    if (root.opened) root.close()
    else root.open()
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.barIdentity, direction)
    return false
  }

  // ---- Settings persistence. A local state file, not shell.json — the
  //      token is a secret, not bar layout, so it never round-trips through
  //      the shared config the bar writes.
  function ensureStateDir() {
    mkdirProc.running = true
  }

  function loadSettingsFromText(text) {
    var parsed = {}
    try { parsed = JSON.parse(text || "{}") } catch (e) { parsed = {} }
    if (typeof parsed.apiToken === "string") root.apiToken = parsed.apiToken
    if (typeof parsed.filter === "string") root.filterQuery = Model.sanitizeFilter(parsed.filter)
    if (typeof parsed.projectFilterId === "string") root.projectFilterId = parsed.projectFilterId
    if (typeof parsed.projectFilterName === "string") root.projectFilterName = parsed.projectFilterName
    if (typeof parsed.quickView === "string" && ["today", "upcoming", "inbox", "all", "custom", "project"].indexOf(parsed.quickView) !== -1
        && (parsed.quickView !== "project" || root.projectFilterId !== ""))
      root.quickView = parsed.quickView
    if (typeof parsed.keybind === "string") root.keybindCombo = parsed.keybind
    if (typeof parsed.panelWidth === "number") root.panelWidth = Math.max(260, Math.min(700, parsed.panelWidth))
    if (typeof parsed.panelHeight === "number") root.panelHeight = Math.max(240, Math.min(800, parsed.panelHeight))
    if (typeof parsed.barCountMode === "string" && ["hide", "today", "inbox", "all"].indexOf(parsed.barCountMode) !== -1)
      root.barCountMode = parsed.barCountMode
    if (typeof parsed.showTaskMeta === "boolean") root.showTaskMeta = parsed.showTaskMeta
    if (typeof parsed.showHeaderQuips === "boolean") root.showHeaderQuips = parsed.showHeaderQuips
    root.settingsLoaded = true
    root.settingsView = root.apiToken === ""
    if (root.apiToken !== "") { refresh(); refreshBarCount() }
  }

  function persistSettings() {
    settingsFile.setText(JSON.stringify({
      apiToken: root.apiToken,
      filter: root.filterQuery,
      quickView: root.quickView,
      projectFilterId: root.projectFilterId,
      projectFilterName: root.projectFilterName,
      keybind: root.keybindCombo,
      panelWidth: root.panelWidth,
      panelHeight: root.panelHeight,
      barCountMode: root.barCountMode,
      showTaskMeta: root.showTaskMeta,
      showHeaderQuips: root.showHeaderQuips
    }, null, 2) + "\n")
    // The token is a secret; keep the file readable only by the user. A
    // short defer gives the atomic write below somewhere to land first.
    Qt.callLater(function() { chmodProc.running = true })
  }

  function saveToken() {
    var value = Model.safeTrim(root.tokenDraft)
    if (value === "") return
    root.apiToken = value
    root.tokenDraft = ""
    tokenField.text = ""
    root.errorText = ""
    root.settingsView = false
    persistSettings()
    refresh()
  }

  function clearToken() {
    root.apiToken = ""
    root.tasks = []
    root.errorText = ""
    root.settingsView = true
    persistSettings()
  }

  function applyFilter(value) {
    var next = Model.sanitizeFilter(value)
    filterField.text = next
    root.quickView = "custom"
    if (next === root.filterQuery) { persistSettings(); refresh(); return }
    root.filterQuery = next
    persistSettings()
    refresh()
  }

  // ---- Popup size (Settings → Advanced).
  function setPanelWidth(width) {
    root.panelWidth = Math.max(260, Math.min(700, width))
    persistSettings()
  }

  function setPanelHeight(height) {
    root.panelHeight = Math.max(240, Math.min(800, height))
    persistSettings()
  }

  function setShowTaskMeta(value) {
    root.showTaskMeta = value
    persistSettings()
    if (value && Object.keys(root.projectsById).length === 0) fetchProjects()
  }

  function setShowHeaderQuips(value) {
    root.showHeaderQuips = value
    persistSettings()
  }

  // ---- Settings keyboard navigation. An explicit ordered chain (not
  //      native Tab-focus-traversal — PanelKeyCatcher intercepts Tab itself
  //      via Keys.priority: BeforeItem, so relying on Qt's own chain would
  //      never see it) that Tab/Shift+Tab and Up/Down both walk while
  //      Settings is open. Conditionally-visible controls (Remove token,
  //      the keybind recorder's two different button sets) are filtered in
  //      or out here rather than kept as fixed slots.
  function settingsFocusChain() {
    var chain = [tokenField, saveTokenButton]
    if (root.apiToken !== "") chain.push(removeTokenButton)
    chain.push(filterField, filterApplyButton)
    chain.push(barCountHideButton, barCountTodayButton, barCountInboxButton, barCountAllButton)
    if (root.recordingKeybind) {
      chain.push(applyKeybindButton, cancelKeybindButton)
    } else {
      chain.push(keybindDefaultButton, recordCustomButton)
      if (root.keybindCombo !== "") chain.push(removeKeybindButton)
    }
    // openTodoistButton is deliberately not part of the chain — it launches
    // an external browser, which can steal window focus from the panel
    // mid-navigation. Still reachable by mouse or the "t" shortcut.
    chain.push(refreshNowButton, keyboardShortcutsButton, showTaskMetaButton, showHeaderQuipsButton)
    chain.push(widthMinusButton, widthPlusButton, heightMinusButton, heightPlusButton)
    // A disabled item silently rejects forceActiveFocus() in Qt Quick —
    // Tab has to skip past it rather than try to land there and fail.
    return chain.filter(function(item) { return item && item.enabled !== false })
  }

  function moveSettingsFocus(direction) {
    var chain = root.settingsFocusChain()
    if (chain.length === 0) return
    var currentIndex = -1
    for (var i = 0; i < chain.length; i++) {
      if (chain[i] && chain[i].activeFocus) { currentIndex = i; break }
    }
    var next = currentIndex === -1 ? 0 : (currentIndex + direction + chain.length) % chain.length
    if (chain[next]) {
      chain[next].forceActiveFocus()
      Qt.callLater(function() { root.ensureSettingsControlVisible(chain[next]) })
    }
  }

  // Settings shares one Flickable with the task list, so a control the
  // chain just focused can easily land outside the currently-scrolled
  // region — scroll just enough to bring it fully into view either way.
  function ensureSettingsControlVisible(item) {
    if (!item) return
    var pos = item.mapToItem(mainColumn, 0, 0)
    var itemTop = pos.y
    var itemBottom = pos.y + item.height
    if (itemTop < scroll.contentY) {
      scroll.contentY = Math.max(0, itemTop - Style.spacing.sm)
    } else if (itemBottom > scroll.contentY + scroll.height) {
      scroll.contentY = itemBottom - scroll.height + Style.spacing.sm
    }
  }

  function openTodoistWebsite() {
    openUrlProc.command = ["xdg-open", "https://app.todoist.com/app/today"]
    openUrlProc.running = true
  }

  function activateFocusedSettingsControl() {
    var chain = root.settingsFocusChain()
    for (var i = 0; i < chain.length; i++) {
      var item = chain[i]
      if (item && item.activeFocus && typeof item.clicked === "function") {
        item.clicked()
        return
      }
    }
  }

  // ---- Quick views. "today"/"inbox" hit /tasks/filter with a canned query;
  //      "all" hits plain /tasks (no filter = every active task); "custom"
  //      reuses whatever filter the Settings field last applied.
  function selectQuickView(view) {
    if (view === root.quickView) return
    root.quickView = view
    root.selectedTaskIndex = -1
    root.taskCursorActive = false
    persistSettings()
    refresh()
  }

  readonly property var quickViewOrder: ["today", "upcoming", "inbox", "all"]

  function cycleQuickView(direction) {
    var idx = root.quickViewOrder.indexOf(root.quickView)
    if (idx === -1) idx = 0
    var next = (idx + direction + root.quickViewOrder.length) % root.quickViewOrder.length
    root.selectQuickView(root.quickViewOrder[next])
  }

  // ---- Keyboard cursor over the task list (arrow keys / j·k, Enter/Space
  //      to complete). Independent of the Tab-driven quick-view cycling and
  //      of the keyboard-shortcut recorder above.
  function moveTaskCursor(delta) {
    if (root.tasks.length === 0) return
    root.taskCursorActive = true
    var next = root.selectedTaskIndex + delta
    if (next < 0) next = 0
    if (next > root.tasks.length - 1) next = root.tasks.length - 1
    root.selectedTaskIndex = next
    Qt.callLater(function() {
      if (taskListView.count > 0) taskListView.positionViewAtIndex(root.selectedTaskIndex, ListView.Contain)
    })
  }

  function activateSelectedTask() {
    if (root.selectedTaskIndex < 0 || root.selectedTaskIndex >= root.tasks.length) return
    var task = root.tasks[root.selectedTaskIndex]
    if (task) root.requestComplete(task.id)
  }

  // ---- Open the selected task on the Todoist website (Enter). Closes the
  //      panel afterward — attention is going to the browser, not staying
  //      here, matching how launching anything else from a panel dismisses it.
  function openSelectedTaskInBrowser() {
    if (root.selectedTaskIndex < 0 || root.selectedTaskIndex >= root.tasks.length) return
    var task = root.tasks[root.selectedTaskIndex]
    if (!task || !task.id) return
    openUrlProc.command = ["xdg-open", "https://app.todoist.com/app/task/" + encodeURIComponent(task.id)]
    openUrlProc.running = true
    root.close()
  }

  // ---- Inline content edit (e).
  function startEditSelectedTask() {
    if (root.selectedTaskIndex < 0 || root.selectedTaskIndex >= root.tasks.length) return
    var task = root.tasks[root.selectedTaskIndex]
    if (!task || root.completingTaskIds.indexOf(task.id) !== -1) return
    root.editDraft = task.content || ""
    root.editingTaskIndex = root.selectedTaskIndex
  }

  function cancelEditTask() {
    root.editingTaskIndex = -1
    root.editDraft = ""
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  // ---- Runs a curl Process with the Todoist Authorization header. The
  //      token is deliberately never placed in `command` — argv is visible
  //      to every local user via /proc or `ps`, so the header is instead
  //      handed to curl over its own stdin as a "-K -" config line (curl's
  //      documented way to keep a secret out of the process list); `command`
  //      itself must include "-K", "-" wherever the header would have gone.
  function runAuthedCurl(proc, command) {
    proc.stdinEnabled = true
    proc.command = command
    proc.running = true
    proc.write("header = \"Authorization: Bearer " + root.apiToken + "\"\n")
    proc.stdinEnabled = false
  }

  function commitEditTask() {
    var index = root.editingTaskIndex
    root.editingTaskIndex = -1
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
    if (index < 0 || index >= root.tasks.length) { root.editDraft = ""; return }
    var task = root.tasks[index]
    var newContent = Model.safeTrim(root.editDraft)
    root.editDraft = ""
    if (!task || newContent === "" || newContent === task.content) return

    var updated = {}
    for (var key in task) updated[key] = task[key]
    updated.content = newContent
    var nextTasks = root.tasks.slice()
    nextTasks[index] = updated
    root.tasks = nextTasks

    root.queueMutation("/tasks/" + encodeURIComponent(task.id), { content: newContent }, "")
  }

  // ---- Serialized task updates. Each item is { path, body, okText };
  //      updateProc runs them one at a time and refreshes once the queue
  //      drains.
  function queueMutation(path, body, okText) {
    root.mutationQueue.push({ path: path, body: body, okText: okText })
    root.processMutationQueue()
  }

  function processMutationQueue() {
    if (updateProc.running || root.mutationQueue.length === 0) return
    var item = root.mutationQueue.shift()
    updateProc.okText = item.okText || ""
    var cmd = ["curl", "-fsS", "--max-time", "10", "-K", "-", "-X", "POST"]
    if (item.body) cmd = cmd.concat(["-H", "Content-Type: application/json", "-d", JSON.stringify(item.body)])
    runAuthedCurl(updateProc, cmd.concat([root.apiBase + item.path]))
  }

  function selectedTask() {
    if (!root.taskCursorActive || root.selectedTaskIndex < 0 || root.selectedTaskIndex >= root.tasks.length) return null
    var task = root.tasks[root.selectedTaskIndex]
    if (!task || root.completingTaskIds.indexOf(task.id) !== -1) return null
    return task
  }

  function replaceTaskLocally(taskId, changes) {
    var next = root.tasks.slice()
    for (var i = 0; i < next.length; i++) {
      if (!next[i] || next[i].id !== taskId) continue
      var updated = {}
      for (var key in next[i]) updated[key] = next[i][key]
      for (var c in changes) updated[c] = changes[c]
      next[i] = updated
    }
    root.tasks = next
  }

  // ---- Priority (1-4 on the selected task). Keys follow Todoist's own
  //      p1-p4 naming; the API counts the other way (4 = p1).
  function setSelectedPriority(level) {
    var task = root.selectedTask()
    if (!task) { root.flashStatus("Select a task first (j/k)"); return }
    var apiPriority = 5 - level
    if (task.priority === apiPriority) return
    root.replaceTaskLocally(task.id, { priority: apiPriority })
    root.queueMutation("/tasks/" + encodeURIComponent(task.id), { priority: apiPriority }, "Priority set to p" + level)
  }

  // ---- Reschedule (s, then t/m/w/n). Sent as due_string so Todoist's own
  //      date parser decides what "next week" means, same as the app.
  readonly property var scheduleChoices: ({
    "t": { due: "today", label: "today" },
    "m": { due: "tomorrow", label: "tomorrow" },
    "w": { due: "next week", label: "next week" },
    "n": { due: "no date", label: "no date" }
  })

  function startSchedule() {
    if (!root.selectedTask()) { root.flashStatus("Select a task first (j/k)"); return }
    root.schedulePending = true
    statusClearTimer.stop()
    root.statusText = "Reschedule: t today · m tomorrow · w next week · n no date"
  }

  function cancelSchedule() {
    if (!root.schedulePending) return
    root.schedulePending = false
    root.statusText = ""
  }

  function handleScheduleKey(t) {
    root.schedulePending = false
    var choice = root.scheduleChoices[String(t).toLowerCase()]
    var task = root.selectedTask()
    if (!choice || !task) { root.statusText = ""; return }
    root.flashStatus("Rescheduling…")
    root.queueMutation("/tasks/" + encodeURIComponent(task.id), { due_string: choice.due, due_lang: "en" },
      choice.due === "no date" ? "Due date removed" : ("Moved to " + choice.label))
  }

  // ---- Undo completion (u). Covers a completion that hasn't been sent
  //      yet (just drop it from the queue), one in flight (reopen once the
  //      close lands), and one already done (reopen now).
  function undoLastCompletion() {
    if (root.undoStack.length === 0) { root.flashStatus("Nothing to undo"); return }
    var stack = root.undoStack.slice()
    var entry = stack.pop()
    root.undoStack = stack
    var queued = root.actionQueue.indexOf(entry.id)
    root.undoCompleting(entry.id)
    if (queued !== -1) {
      root.actionQueue.splice(queued, 1)
      root.flashStatus("Restored “" + entry.content + "”")
      return
    }
    if (actionProc.running && actionProc.pendingTaskId === entry.id) {
      actionProc.reopenAfter = entry.id
      actionProc.reopenContent = entry.content
      return
    }
    root.queueMutation("/tasks/" + encodeURIComponent(entry.id) + "/reopen", null, "Restored “" + entry.content + "”")
  }

  // ---- Project picker.
  function openProjectPicker(mode) {
    if (root.apiToken === "") return
    if (mode === "move") {
      var task = root.selectedTask()
      if (!task) { root.flashStatus("Select a task first (j/k)"); return }
      root.projectPickerTaskId = task.id
    }
    if (root.projects.length === 0) fetchProjects()
    root.projectPickerMode = mode
    root.projectPickerQuery = ""
    root.projectPickerIndex = 0
    root.projectPickerOpen = true
  }

  function closeProjectPicker() {
    root.projectPickerOpen = false
    root.projectPickerTaskId = ""
  }

  function moveProjectPickerCursor(delta) {
    var n = root.projectPickerResults.length
    if (n === 0) return
    root.projectPickerIndex = Math.max(0, Math.min(n - 1, root.projectPickerIndex + delta))
  }

  function chooseProject(project) {
    if (!project) return
    var mode = root.projectPickerMode
    var taskId = root.projectPickerTaskId
    root.closeProjectPicker()
    if (mode === "move") {
      if (taskId === "") return
      root.queueMutation("/tasks/" + encodeURIComponent(taskId) + "/move", { project_id: project.id }, "Moved to #" + project.name)
      return
    }
    root.projectFilterId = project.id
    root.projectFilterName = project.name
    root.quickView = "project"
    root.selectedTaskIndex = -1
    root.taskCursorActive = false
    root.tasks = []
    persistSettings()
    refresh()
  }

  function handleProjectPickerKey(event) {
    if (event.key === Qt.Key_Escape) { root.closeProjectPicker(); return }
    if (event.key === Qt.Key_Down || (event.key === Qt.Key_J && (event.modifiers & Qt.ControlModifier))
        || (event.key === Qt.Key_N && (event.modifiers & Qt.ControlModifier))) { root.moveProjectPickerCursor(1); return }
    if (event.key === Qt.Key_Up || (event.key === Qt.Key_K && (event.modifiers & Qt.ControlModifier))
        || (event.key === Qt.Key_P && (event.modifiers & Qt.ControlModifier))) { root.moveProjectPickerCursor(-1); return }
    if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      root.chooseProject(root.projectPickerResults[root.projectPickerIndex])
      return
    }
    if (event.key === Qt.Key_Backspace) {
      root.projectPickerQuery = root.projectPickerQuery.slice(0, -1)
      root.projectPickerIndex = 0
      return
    }
    if (event.text && event.text.length === 1 && event.text >= " " && !(event.modifiers & Qt.ControlModifier)) {
      root.projectPickerQuery += event.text
      root.projectPickerIndex = 0
    }
  }

  function ensureLabelNames() {
    if (root.apiToken === "" || labelCacheProc.running) return
    if (root.labelsFetchedAt !== 0 && Date.now() - root.labelsFetchedAt < 10 * 60 * 1000) return
    runAuthedCurl(labelCacheProc, ["curl", "-fsS", "--max-time", "10", "-K", "-", Model.pagedUrl(root.apiBase + "/labels", "")])
  }

  // ---- Delete (the selected task, via "x" or a task row's delete button).
  //      Confirmed first — unlike completing, this can't be undone from here.
  function requestDeleteSelected() {
    if (root.selectedTaskIndex < 0 || root.selectedTaskIndex >= root.tasks.length) return
    var task = root.tasks[root.selectedTaskIndex]
    if (!task) return
    root.requestDeleteTask(task.id, task.content || "")
  }

  function requestDeleteTask(taskId, content) {
    root.pendingDeleteTaskId = taskId
    root.pendingDeleteTaskContent = content
    confirmDialog.selectedIndex = 0
    confirmDialog.opened = true
  }

  function cancelDeleteTask() {
    confirmDialog.opened = false
    root.pendingDeleteTaskId = ""
    root.pendingDeleteTaskContent = ""
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function confirmDeleteTask() {
    confirmDialog.opened = false
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
    var taskId = root.pendingDeleteTaskId
    root.pendingDeleteTaskId = ""
    root.pendingDeleteTaskContent = ""
    if (taskId === "") return
    root.tasks = root.tasks.filter(function(t) { return !t || t.id !== taskId })
    runAuthedCurl(deleteProc, ["curl", "-fsS", "--max-time", "10", "-K", "-", "-X", "DELETE",
      root.apiBase + "/tasks/" + encodeURIComponent(taskId)])
  }

  // ---- Task list. Every mutating action (add/complete/edit/delete/view
  //      switch) and both poll timers funnel through this one function, so
  //      "avoid duplicate requests" only has to be solved once: if a fetch
  //      is already in flight, don't start a second curl process — just
  //      remember that a fresh one is wanted and let listProc's own exit
  //      handler fire it once the in-flight one finishes. That's how an
  //      "immediate" refresh stays immediate without ever running two list
  //      fetches at the same time.
  // Shared by refresh() (the popup's own list) and refreshBarCount() (the
  // bar badge's independent count) — same three endpoints either way.
  function urlForView(view) {
    if (view === "all") return root.apiBase + "/tasks"
    if (view === "project") return root.apiBase + "/tasks?project_id=" + encodeURIComponent(root.projectFilterId)
    var query = view === "inbox" ? "#Inbox"
      : view === "upcoming" ? "overdue | next 7 days"
      : view === "custom" ? root.filterQuery
      : "today | overdue"
    return root.apiBase + "/tasks/filter?query=" + encodeURIComponent(query) + "&lang=en"
  }

  function refresh() {
    if (root.apiToken === "") {
      root.settingsView = true
      return
    }
    if (listProc.running || listProc.busy) { root.refreshPending = true; return }
    root.refreshPending = false
    root.loading = true
    root.errorText = ""

    listProc.busy = true
    listProc.view = root.quickView
    listProc.baseUrl = root.urlForView(root.quickView)
    listProc.accumulated = []
    listProc.pages = 0
    fetchListPage("")
    // Fetched once and cached rather than every refresh -- a renamed
    // project won't show up until the next fetch (token save or restart).
    // Projects drive the picker, All-view grouping and the #Project line.
    if (root.projects.length === 0) fetchProjects()
    // A fetch just actually started — push both poll timers' next tick out
    // from here rather than from whenever the panel happened to open, so a
    // background/interval tick can't land moments after a refresh some
    // other action already triggered.
    openRefreshTimer.restart()
    backgroundRefreshTimer.restart()
  }

  function fetchListPage(cursor) {
    runAuthedCurl(listProc, ["curl", "-fsS", "--max-time", "10", "-K", "-", Model.pagedUrl(listProc.baseUrl, cursor)])
  }

  // Lands a fully paged task list. Keeps the keyboard cursor on the same
  // task (by id) when the list reshuffles underneath it, instead of on the
  // same row number.
  function applyFetchedTasks(results) {
    var selectedId = ""
    if (root.selectedTaskIndex >= 0 && root.selectedTaskIndex < root.tasks.length && root.tasks[root.selectedTaskIndex])
      selectedId = root.tasks[root.selectedTaskIndex].id
    var sorted = Model.sortedTasks(results)
    if (root.quickView === "all" && root.projects.length > 0) sorted = Model.groupByProject(sorted, root.projects)
    root.tasks = sorted
    if (selectedId !== "") {
      for (var i = 0; i < sorted.length; i++) if (sorted[i] && sorted[i].id === selectedId) { root.selectedTaskIndex = i; break }
    }
    root.errorText = ""
    root.lastSyncedAt = Date.now()
    root.refreshBarCount()
  }

  // ---- Bar count (Settings → Bar Count). Independent of whichever tab the
  //      popup itself is showing. Skips the request entirely when the
  //      chosen mode happens to match the popup's current tab — reuses
  //      root.taskCount instead of duplicating the fetch.
  function refreshBarCount() {
    if (root.barCountMode === "hide" || root.apiToken === "") return
    if (root.barCountMode === root.quickView) {
      root.barCountValue = root.taskCount
      return
    }
    if (barCountProc.running) return
    barCountProc.baseUrl = root.urlForView(root.barCountMode)
    barCountProc.total = 0
    barCountProc.pages = 0
    runAuthedCurl(barCountProc, ["curl", "-fsS", "--max-time", "10", "-K", "-", Model.pagedUrl(barCountProc.baseUrl, "")])
  }

  function setBarCountMode(mode) {
    if (mode === root.barCountMode) return
    root.barCountMode = mode
    persistSettings()
    root.refreshBarCount()
  }

  // ---- Project names for the #Project meta line — tasks only carry
  //      project_id, so this is the one place that resolves ids to names.
  function fetchProjects() {
    if (root.apiToken === "" || projectsProc.running) return
    runAuthedCurl(projectsProc, ["curl", "-fsS", "--max-time", "10", "-K", "-", Model.pagedUrl(root.apiBase + "/projects", "")])
  }

  // ---- Quick add. Uses Todoist's own Quick Add parser (/tasks/quick) so
  //      "p1"/"p2"/"p3"/"p4", "#Project", "@label", and natural-language
  //      due dates work exactly like typing into Todoist itself. A bare
  //      task with no date hint gets " today" appended so it defaults to
  //      due today instead of no due date. Any "@word" first sends for the
  //      label list (fresh each time, so a just-created label is found) and
  //      is matched to a label here — see Model.resolveQuickAddLabels.
  function submitQuickAdd() {
    var content = Model.safeTrim(root.quickAddText)
    if (content === "" || root.quickAddSubmitting || root.apiToken === "") return
    root.quickAddSubmitting = true
    root.errorText = ""
    if (/(^|\s)@\S/.test(content)) {
      labelsProc.pendingContent = content
      runAuthedCurl(labelsProc, ["curl", "-fsS", "--max-time", "10", "-K", "-", root.apiBase + "/labels?limit=200"])
    } else {
      sendQuickAdd(content, [])
    }
  }

  function sendQuickAdd(content, labelNames) {
    var resolved = Model.resolveQuickAddLabels(content, labelNames)
    var text = Model.quickAddHasDueHint(resolved.text) ? resolved.text : (resolved.text + " today")
    createProc.pendingLabels = resolved.labels
    runAuthedCurl(createProc, ["curl", "-fsS", "--max-time", "10", "-K", "-", "-X", "POST",
      "-H", "Content-Type: application/json",
      "-d", JSON.stringify({ text: text }),
      root.apiBase + "/tasks/quick"])
  }

  // ---- Complete task. Marked "completing" (struck through, dimmed) right
  //      away for feedback, then actually removed from the list a moment
  //      later — the API call itself fires immediately, only the row's
  //      disappearance is delayed.
  function requestComplete(taskId) {
    if (taskId === "" || root.completingTaskIds.indexOf(taskId) !== -1) return
    root.completingTaskIds = root.completingTaskIds.concat([taskId])
    var content = ""
    for (var i = 0; i < root.tasks.length; i++) if (root.tasks[i] && root.tasks[i].id === taskId) { content = root.tasks[i].content || ""; break }
    var stack = root.undoStack.concat([{ id: taskId, content: content }])
    root.undoStack = stack.length > 20 ? stack.slice(stack.length - 20) : stack
    root.flashStatus("Completed “" + content + "” · u to undo")
    root.pendingRemovalIds.push(taskId)
    root.actionQueue.push(taskId)
    processActionQueue()
    completionRemovalTimer.restart()
  }

  // Undoes the optimistic "completing" state for one task without touching
  // any other task mid-completion — used when the close call itself fails,
  // so a failed complete doesn't still get silently removed 700ms later by
  // flushCompletedRemovals()'s own blind removal-by-id.
  function undoCompleting(taskId) {
    root.completingTaskIds = root.completingTaskIds.filter(function(id) { return id !== taskId })
    root.pendingRemovalIds = root.pendingRemovalIds.filter(function(id) { return id !== taskId })
  }

  function flushCompletedRemovals() {
    var ids = root.pendingRemovalIds
    root.pendingRemovalIds = []
    root.tasks = root.tasks.filter(function(t) { return !t || ids.indexOf(t.id) === -1 })
    root.completingTaskIds = root.completingTaskIds.filter(function(id) { return ids.indexOf(id) === -1 })
    // Refresh now, once the strike-through/dim animation has actually
    // settled — not from actionProc's own success handler directly, which
    // could arrive before the 700ms delay above and have this task's row
    // vanish outright (a full list replacement) instead of visibly
    // completing first.
    root.refresh()
  }

  function processActionQueue() {
    if (actionProc.running || root.actionQueue.length === 0) return
    var taskId = root.actionQueue.shift()
    actionProc.pendingTaskId = taskId
    runAuthedCurl(actionProc, ["curl", "-fsS", "--max-time", "10", "-K", "-", "-X", "POST",
      root.apiBase + "/tasks/" + encodeURIComponent(taskId) + "/close"])
  }

  // ---- Keyboard shortcut recording. Mirrors a stripped-down Hyprland key
  //      combo into "MOD + MOD + KEY" form; set-keybind.sh does the actual
  //      ~/.config/hypr/bindings.lua edit (backup + reload + auto-rollback).
  function isBareModifier(key) {
    return key === Qt.Key_Super_L || key === Qt.Key_Super_R || key === Qt.Key_Meta
      || key === Qt.Key_Control || key === Qt.Key_Shift || key === Qt.Key_Alt || key === Qt.Key_AltGr
  }

  function hyprKeyName(key) {
    if (key >= Qt.Key_A && key <= Qt.Key_Z) return String.fromCharCode(key)
    if (key >= Qt.Key_0 && key <= Qt.Key_9) return String.fromCharCode(key)
    if (key >= Qt.Key_F1 && key <= Qt.Key_F12) return "F" + (key - Qt.Key_F1 + 1)
    var names = {}
    names[Qt.Key_Space] = "SPACE"
    names[Qt.Key_Return] = "RETURN"
    names[Qt.Key_Enter] = "RETURN"
    names[Qt.Key_Tab] = "TAB"
    names[Qt.Key_Backspace] = "BACKSPACE"
    names[Qt.Key_Comma] = "comma"
    names[Qt.Key_Period] = "period"
    names[Qt.Key_Minus] = "minus"
    names[Qt.Key_Equal] = "equal"
    names[Qt.Key_Slash] = "slash"
    return names[key] || ""
  }

  function startRecordingKeybind() {
    root.recordingKeybind = true
    root.pendingKeybindCombo = ""
    root.keybindRecordError = ""
    root.keybindApplyStatus = ""
  }

  function cancelRecordingKeybind() {
    root.recordingKeybind = false
    root.pendingKeybindCombo = ""
    root.keybindRecordError = ""
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function handleKeybindRecordKey(event) {
    if (event.key === Qt.Key_Escape && event.modifiers === Qt.NoModifier) {
      root.cancelRecordingKeybind()
      event.accepted = true
      return
    }
    if (root.isBareModifier(event.key)) { event.accepted = true; return }

    var mods = []
    if (event.modifiers & Qt.MetaModifier) mods.push("SUPER")
    if (event.modifiers & Qt.ControlModifier) mods.push("CTRL")
    if (event.modifiers & Qt.AltModifier) mods.push("ALT")
    if (event.modifiers & Qt.ShiftModifier) mods.push("SHIFT")

    var keyStr = root.hyprKeyName(event.key)
    if (keyStr === "") {
      root.keybindRecordError = "Unsupported key — try a letter, digit, F-key, or punctuation key."
      event.accepted = true
      return
    }
    if (mods.length === 0) {
      root.keybindRecordError = "Add a modifier (Super/Ctrl/Alt/Shift) — a bare key would break typing everywhere."
      event.accepted = true
      return
    }

    root.keybindRecordError = ""
    root.pendingKeybindCombo = mods.join(" + ") + " + " + keyStr
    event.accepted = true
  }

  function applyKeybindCombo(combo) {
    if (combo === "" || root.keybindApplyStatus === "applying") return
    root.keybindApplyStatus = "applying"
    root.keybindApplyError = ""
    keybindProc.pendingApply = combo
    keybindProc.command = ["bash", root.pluginDir + "/set-keybind.sh", combo]
    keybindProc.running = true
  }

  function removeKeybindCombo() {
    if (root.keybindCombo === "" || root.keybindApplyStatus === "applying") return
    root.keybindApplyStatus = "applying"
    root.keybindApplyError = ""
    keybindProc.pendingApply = ""
    keybindProc.command = ["bash", root.pluginDir + "/set-keybind.sh", "__REMOVE__"]
    keybindProc.running = true
  }

  Component.onCompleted: {
    ensureStateDir()
    Qt.callLater(function() { settingsFile.reload() })
  }

  // ---- Processes -----------------------------------------------------

  Process {
    id: mkdirProc
    command: ["mkdir", "-p", root.stateDir]
  }

  Process {
    id: chmodProc
    command: ["chmod", "600", root.settingsPath]
  }

  // Task list, one page per run. The exit handler either starts the next
  // page (next_cursor) or lands the whole accumulated list at once, so the
  // list never flickers through partial pages. A page cap keeps a runaway
  // cursor from looping forever.
  Process {
    id: listProc
    property string view: ""
    property string baseUrl: ""
    property var accumulated: []
    property int pages: 0
    // True from the first page request until the list lands or fails,
    // including the gaps between pages when the Process itself is idle.
    property bool busy: false
    stdout: StdioCollector {
      id: listOut
      waitForEnd: true
    }
    stderr: StdioCollector {
      id: listErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      if (exitCode !== 0) {
        listProc.busy = false
        root.loading = false
        root.errorText = Model.errorMessageForExit(exitCode, listErr.text)
        if (root.refreshPending) Qt.callLater(root.refresh)
        return
      }
      // Wait a tick so listOut has the response if it lagged the exit.
      Qt.callLater(function() {
        var parsed = null
        try { parsed = JSON.parse(String(listOut.text || "").trim()) } catch (e) { parsed = null }
        if (!parsed) {
          listProc.busy = false
          root.loading = false
          root.errorText = "Couldn't read the response from Todoist."
          if (root.refreshPending) root.refresh()
          return
        }
        listProc.accumulated = listProc.accumulated.concat(parsed.results || [])
        listProc.pages += 1
        // A view switch mid-fetch already queued a fresh refresh; don't
        // spend more pages on the old view.
        if (parsed.next_cursor && listProc.pages < 15 && !root.refreshPending) {
          root.fetchListPage(parsed.next_cursor)
          return
        }
        // Only a complete list lands; a partial one cut short by a pending
        // refresh is dropped, since that refresh is about to replace it.
        var complete = !parsed.next_cursor || listProc.pages >= 15
        listProc.busy = false
        root.loading = false
        if (complete && listProc.view === root.quickView && listProc.baseUrl === root.urlForView(root.quickView)) root.applyFetchedTasks(listProc.accumulated)
        listProc.accumulated = []
        if (root.refreshPending) root.refresh()
      })
    }
  }

  // Independent background count for the bar badge (Settings → Bar Count).
  // Best-effort: a failed fetch here just keeps the last known value — this
  // is a bar-pill nicety, not core functionality the way the popup's own
  // task list is, so it doesn't surface an error anywhere.
  Process {
    id: barCountProc
    property string baseUrl: ""
    property int total: 0
    property int pages: 0
    stdout: StdioCollector {
      id: barCountOut
      waitForEnd: true
    }
    stderr: StdioCollector {
      id: barCountErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      if (exitCode !== 0) return
      Qt.callLater(function() {
        var parsed = null
        try { parsed = JSON.parse(String(barCountOut.text || "").trim()) } catch (e) { return }
        if (!parsed) return
        barCountProc.total += (parsed.results || []).length
        barCountProc.pages += 1
        if (parsed.next_cursor && barCountProc.pages < 15) {
          root.runAuthedCurl(barCountProc, ["curl", "-fsS", "--max-time", "10", "-K", "-",
            Model.pagedUrl(barCountProc.baseUrl, parsed.next_cursor)])
          return
        }
        root.barCountValue = barCountProc.total
      })
    }
  }

  Process {
    id: projectsProc
    stdout: StdioCollector {
      id: projectsOut
      waitForEnd: true
      onStreamFinished: {
        var raw = String(text || "").trim()
        if (raw === "") return
        try {
          var parsed = JSON.parse(raw)
          var results = (parsed && parsed.results) ? parsed.results : []
          var byId = {}
          for (var i = 0; i < results.length; i++) byId[results[i].id] = results[i].name
          root.projectsById = byId
          root.projects = Model.orderedProjects(results)
          // The All view groups by project; regroup now that order is known.
          if (root.quickView === "all" && root.tasks.length > 0)
            root.tasks = Model.groupByProject(Model.sortedTasks(root.tasks), root.projects)
        } catch (e) { /* keep whatever project names we already had */ }
      }
    }
    stderr: StdioCollector {
      id: projectsErr
      waitForEnd: true
    }
  }

  // Cached label names for the quick-add preview only.
  Process {
    id: labelCacheProc
    stdout: StdioCollector {
      id: labelCacheOut
      waitForEnd: true
      onStreamFinished: {
        try {
          var parsed = JSON.parse(String(text || "").trim())
          root.labelNamesCache = ((parsed && parsed.results) || []).map(function(label) { return label.name })
          root.labelsFetchedAt = Date.now()
        } catch (e) { /* keep the old cache */ }
      }
    }
  }

  // Label names for quick add's "@word" matching. Best-effort: if the fetch
  // fails, the text is sent as typed, the same as before label matching.
  Process {
    id: labelsProc
    property string pendingContent: ""
    property var names: []
    stdout: StdioCollector {
      id: labelsOut
      waitForEnd: true
      onStreamFinished: {
        try {
          var parsed = JSON.parse(String(text || "").trim())
          var results = (parsed && parsed.results) ? parsed.results : []
          labelsProc.names = results.map(function(label) { return label.name })
        } catch (e) {
          labelsProc.names = []
        }
      }
    }
    stderr: StdioCollector {
      id: labelsErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      // Wait a tick so labelsOut has the response if it lagged the exit.
      Qt.callLater(function() {
        var names = exitCode === 0 ? labelsProc.names : []
        labelsProc.names = []
        root.sendQuickAdd(labelsProc.pendingContent, names)
      })
    }
  }

  Process {
    id: createProc
    // Labels matched from "@word"s, set on the new task once it exists.
    property var pendingLabels: []
    stdout: StdioCollector {
      id: createOut
      waitForEnd: true
    }
    stderr: StdioCollector {
      id: createErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      if (exitCode !== 0) {
        root.quickAddSubmitting = false
        root.errorText = Model.errorMessageForExit(exitCode, createErr.text)
        return
      }
      root.quickAddText = ""
      quickAddField.text = ""
      if (createProc.pendingLabels.length === 0) {
        root.quickAddSubmitting = false
        root.refresh()
        return
      }
      // Wait a tick so createOut has the response if it lagged the exit.
      Qt.callLater(function() {
        var task = null
        try { task = JSON.parse(String(createOut.text || "").trim()) } catch (e) {}
        if (!task || !task.id) {
          root.quickAddSubmitting = false
          root.errorText = "Added the task, but couldn't set its labels."
          root.refresh()
          return
        }
        var labels = (task.labels || []).slice()
        for (var i = 0; i < createProc.pendingLabels.length; i++)
          if (labels.indexOf(createProc.pendingLabels[i]) === -1) labels.push(createProc.pendingLabels[i])
        runAuthedCurl(labelTaskProc, ["curl", "-fsS", "--max-time", "10", "-K", "-", "-X", "POST",
          "-H", "Content-Type: application/json",
          "-d", JSON.stringify({ labels: labels }),
          root.apiBase + "/tasks/" + encodeURIComponent(task.id)])
      })
    }
  }

  Process {
    id: labelTaskProc
    stderr: StdioCollector {
      id: labelTaskErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      root.quickAddSubmitting = false
      if (exitCode !== 0) root.errorText = "Added the task, but couldn't set its labels: "
        + Model.errorMessageForExit(exitCode, labelTaskErr.text)
      root.refresh()
    }
  }

  Process {
    id: actionProc
    // Which task this run is closing — lets the failure path undo the
    // optimistic strike-through for exactly that task, not whichever one
    // happens to be at the front of a since-mutated queue/list.
    property string pendingTaskId: ""
    // Set by undo (u) while this task's close is still in flight.
    property string reopenAfter: ""
    property string reopenContent: ""
    stderr: StdioCollector {
      id: actionErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      var reopenId = actionProc.reopenAfter
      actionProc.reopenAfter = ""
      if (reopenId !== "" && reopenId === actionProc.pendingTaskId) {
        if (exitCode === 0) root.queueMutation("/tasks/" + encodeURIComponent(reopenId) + "/reopen", null,
          "Restored “" + actionProc.reopenContent + "”")
        else root.refresh()
        Qt.callLater(root.processActionQueue)
        return
      }
      if (exitCode !== 0) {
        root.errorText = Model.errorMessageForExit(exitCode, actionErr.text)
        // The close didn't actually happen — don't let it still get
        // removed 700ms later as if it had. Refresh right away too, since
        // there's no completion animation to protect on a failure.
        root.undoCompleting(actionProc.pendingTaskId)
        root.refresh()
      }
      // On success, flushCompletedRemovals() (fired by the existing 700ms
      // timer) is what triggers the refresh — see its own comment for why.
      Qt.callLater(root.processActionQueue)
    }
  }

  Process {
    id: deleteProc
    stderr: StdioCollector {
      id: deleteErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      if (exitCode !== 0) root.errorText = Model.errorMessageForExit(exitCode, deleteErr.text)
      // Delete's optimistic removal is immediate and permanent (no delayed
      // animation like complete has), so refreshing right away either way
      // is safe — reconciles a failed delete's local removal on failure,
      // confirms server-truth on success.
      root.refresh()
    }
  }

  Process {
    id: updateProc
    property string okText: ""
    stderr: StdioCollector {
      id: updateErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      if (exitCode !== 0) {
        root.errorText = Model.errorMessageForExit(exitCode, updateErr.text)
        if (root.statusText !== "" && !root.schedulePending) root.statusText = ""
      } else if (updateProc.okText !== "") {
        root.flashStatus(updateProc.okText)
      }
      if (root.mutationQueue.length > 0) Qt.callLater(root.processMutationQueue)
      else root.refresh()
    }
  }

  Timer {
    id: statusClearTimer
    interval: 5000
    repeat: false
    onTriggered: if (!root.schedulePending) root.statusText = ""
  }

  Process {
    id: openUrlProc
  }

  Timer {
    id: completionRemovalTimer
    interval: 700
    repeat: false
    onTriggered: root.flushCompletedRemovals()
  }

  Process {
    id: keybindProc
    property string pendingApply: ""
    stderr: StdioCollector {
      id: keybindErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      if (exitCode === 0) {
        root.keybindCombo = keybindProc.pendingApply
        root.keybindApplyStatus = ""
        root.keybindApplyError = ""
        root.recordingKeybind = false
        root.pendingKeybindCombo = ""
        persistSettings()
      } else {
        root.keybindApplyStatus = "error"
        root.keybindApplyError = (keybindErr.text || "").trim() || "Failed to apply keybind."
      }
    }
  }

  FileView {
    id: settingsFile
    path: root.settingsPath
    watchChanges: false
    atomicWrites: true
    printErrors: false
    onLoaded: root.loadSettingsFromText(text())
    onLoadFailed: root.loadSettingsFromText("")
  }

  // Two polling timers, mutually exclusive by `root.opened` so they never
  // both drive a refresh at once (they used to overlap: the 15-minute one
  // ran unconditionally, the 5-minute one only gated on `opened` — meaning
  // while the panel was open, both were live and could each independently
  // trigger a fetch). Background poll keeps the bar's count fresh — and
  // fresh only, no urgency — while the panel's closed and nobody's looking
  // at the list; open poll is the only one that matters while someone
  // actually has the panel up, so it's the only one that gets tightened.
  // Neither is "aggressive" — every actual refresh (add/complete/edit/
  // delete/view-switch) already happens immediately via refresh() itself;
  // these two only cover the gaps between user actions.
  Timer {
    id: backgroundRefreshTimer
    interval: 20 * 60 * 1000
    running: !root.opened && root.apiToken !== ""
    repeat: true
    onTriggered: { root.refresh(); root.refreshBarCount() }
  }

  Timer {
    id: openRefreshTimer
    interval: 2 * 60 * 1000
    running: root.opened && root.apiToken !== ""
    repeat: true
    onTriggered: { root.refresh(); root.refreshBarCount() }
  }

  // ---- Rotating header subtitle ("trail of fading text"), same mechanism
  //      as the built-in Wi-Fi panel's connection-phrase cycler: a Timer
  //      advances the phrase index, wrapped in a fade-out/fade-in on the
  //      subtitle Text (taskPhraseText, in the header UI below) so the
  //      swap itself is never an abrupt cut. Only runs while there's
  //      actually a phrase to show (headerStatsVisible) — same gating
  //      Wi-Fi uses ("only while actively connected") — and while Settings
  //      → General's "Rotating status phrases" toggle is on (off leaves
  //      the subtitle line blank instead of frozen on the last phrase).
  Timer {
    id: taskPhraseTimer
    interval: 2800
    running: root.headerStatsVisible && root.showHeaderQuips
    repeat: true
    onTriggered: taskPhraseSwap.restart()
  }

  SequentialAnimation {
    id: taskPhraseSwap
    PropertyAnimation {
      target: taskPhraseText; property: "opacity"
      to: 0.0; duration: 180; easing.type: Easing.OutQuad
    }
    ScriptAction {
      script: root.taskPhraseIndex = (root.taskPhraseIndex + 1) % root.taskPhrases.length
    }
    PropertyAnimation {
      target: taskPhraseText; property: "opacity"
      to: 1.0; duration: 260; easing.type: Easing.InQuad
    }
  }

  // Stops a fade stuck mid-animation (e.g. Settings opened mid-cycle) and
  // snaps the subtitle back to fully visible, matching the reference's own
  // cleanup on its equivalent state change.
  onHeaderStatsVisibleChanged: {
    if (!root.headerStatsVisible) {
      taskPhraseSwap.stop()
      taskPhraseText.opacity = 1.0
    }
  }

  // Same cleanup when the toggle itself turns the phrases off mid-fade —
  // otherwise the subtitle could be left at opacity 0 forever, showing as a
  // baffling blank line even after it's turned back on.
  onShowHeaderQuipsChanged: {
    taskPhraseSwap.stop()
    taskPhraseText.opacity = 1.0
  }

  // ---- Settings' keyboard-navigable controls. Plain Button/PanelActionButton
  //      with focusable:true still won't cycle via Tab here: once a button
  //      genuinely holds Qt's activeFocus, PanelKeyCatcher's
  //      Keys.priority: BeforeItem interception stops applying to it (that
  //      mechanism only intercepts for whichever item currently holds
  //      activeFocus — normally keyCatcher itself, never a focused
  //      descendant). Each control has to catch Tab/Backtab itself, same as
  //      tokenField/filterField already do, so this wraps that once instead
  //      of repeating it on every button.
  component NavButton: Button {
    focusable: true
    activeFocusOnTab: false
    Keys.onPressed: function(event) {
      if (event.key === Qt.Key_Tab) { root.moveSettingsFocus(1); event.accepted = true }
      else if (event.key === Qt.Key_Backtab) { root.moveSettingsFocus(-1); event.accepted = true }
    }
  }

  component NavActionButton: PanelActionButton {
    focusable: true
    activeFocusOnTab: false
    Keys.onPressed: function(event) {
      if (event.key === Qt.Key_Tab) { root.moveSettingsFocus(1); event.accepted = true }
      else if (event.key === Qt.Key_Backtab) { root.moveSettingsFocus(-1); event.accepted = true }
    }
  }

  // ---- Header stats grid — same label/value pairing the built-in network
  //      panel uses for its Ping/Packet Loss/IP/Gateway grid.
  component StatLabel: Text {
    color: root.contentForeground
    opacity: 0.6
    font.family: root.contentFontFamily
    font.pixelSize: Style.font.bodySmall
  }

  component StatValue: Text {
    elide: Text.ElideRight
    color: root.contentForeground
    font.family: root.contentFontFamily
    font.pixelSize: Style.font.bodySmall
  }

  // ---- One task row: complete button + content + due label. ----------
  component TaskRow: Item {
    id: row
    required property var task
    // Not named "index" — a delegate instantiating this component also
    // needs its own ListView-injected "required property int index", and
    // QML won't let two same-named required properties coexist between a
    // component and the instance declaring it (matches the built-in
    // bluetooth panel's DeviceRow/rowIndex convention).
    required property int rowIndex
    property bool hasCursor: false

    readonly property bool overdue: Model.taskIsOverdue(task)
    readonly property string dueLabel: Model.taskDueLabel(task)
    readonly property string metaLabel: root.showTaskMeta && task
      ? Model.taskMetaLabel(task, root.projectsById[task.project_id]) : ""
    readonly property bool completing: task ? root.completingTaskIds.indexOf(task.id) !== -1 : false
    readonly property bool editing: root.editingTaskIndex === rowIndex
    // Todoist priority colors (API priority 4 = p1, the most urgent, down
    // to 1 = p4/no priority). Fixed, theme-independent hex — these carry a
    // specific meaning ("this is p1") the same way in every theme, unlike
    // an accent color that's meant to shift with the user's theme.
    readonly property color textColor: {
      if (!task) return root.contentForeground
      if (task.priority === 4) return "#eb5757"
      if (task.priority === 3) return "#f2b84b"
      if (task.priority === 2) return "#4a90d2"
      return root.contentForeground
    }

    // editField.text isn't kept bound to root.editDraft once the user has
    // typed in it once (assigning to a QML property severs a declarative
    // binding on it) — re-sync explicitly whenever this row starts editing.
    onEditingChanged: {
      if (editing) {
        editField.text = root.editDraft
        Qt.callLater(function() {
          if (row.editing) { editField.forceActiveFocus(); editField.selectAll() }
        })
      }
    }

    height: Math.max(checkBtn.height, textColumn.implicitHeight) + Style.spacing.sm * 2

    Rectangle {
      anchors.fill: parent
      anchors.margins: -Style.spacing.xs
      radius: Style.cornerRadius
      visible: row.hasCursor
      color: Style.hoverFillFor(root.contentForeground, Commons.Color.accent)
    }

    PanelActionButton {
      id: checkBtn
      anchors.left: parent.left
      anchors.top: parent.top
      anchors.topMargin: Style.spacing.sm
      iconText: row.completing ? "●" : "○"
      tooltipText: "Mark complete (Space)"
      foreground: row.textColor
      enabled: !row.completing
      onClicked: root.requestComplete(row.task ? row.task.id : "")
    }

    Column {
      id: textColumn
      anchors.left: checkBtn.right
      anchors.leftMargin: Style.spacing.sm
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.topMargin: Style.spacing.sm
      spacing: 2

      Text {
        visible: !row.editing
        height: visible ? implicitHeight : 0
        width: parent.width
        text: row.task ? row.task.content : ""
        textFormat: Text.PlainText
        opacity: row.completing ? 0.5 : 1.0
        font.strikeout: row.completing
        color: row.textColor
        wrapMode: Text.WordWrap
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.body
      }

      TextField {
        id: editField
        visible: row.editing
        height: visible ? implicitHeight : 0
        width: parent.width
        onTextChanged: if (row.editing) root.editDraft = text
        onAccepted: root.commitEditTask()
        Keys.onEscapePressed: root.cancelEditTask()
      }

      Text {
        visible: row.dueLabel !== "" && !row.editing
        height: visible ? implicitHeight : 0
        width: parent.width
        text: row.dueLabel
        textFormat: Text.PlainText
        color: row.overdue ? Commons.Color.urgent : Qt.darker(root.contentForeground, 1.5)
        wrapMode: Text.WordWrap
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.caption
      }

      Text {
        visible: row.metaLabel !== "" && !row.editing
        height: visible ? implicitHeight : 0
        width: parent.width
        text: row.metaLabel
        textFormat: Text.PlainText
        color: Qt.darker(root.contentForeground, 1.7)
        wrapMode: Text.WordWrap
        font.family: root.contentFontFamily
        font.pixelSize: Style.font.caption
      }
    }
  }

  // ---- Chrome ----------------------------------------------------------

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    // Drops right below the bar icon, not centered on the whole bar.
    centerOnBar: false
    focusTarget: keyCatcher
    // Fixed size (Settings → Advanced), not derived from mainColumn's
    // implicitHeight — content that doesn't fit scrolls inside the
    // Flickable below rather than resizing the window around it.
    contentWidth: panel.fittedContentWidth(root.panelWidth)
    contentHeight: panel.fittedContentHeight(root.panelHeight)
    // KeyboardPanel's own default (popup-padding, 14px) reads as cramped
    // right next to a bordered control like the quick-add field — its own
    // border sitting close to the card's border reads tighter than the same
    // gap next to plain text. A bit more room on all four sides fixes it.
    padding: Style.space(20)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      clip: true
      blocked: tokenField.activeFocus || filterField.activeFocus || quickAddField.activeFocus || root.recordingKeybind || confirmDialog.opened || root.editingTaskIndex !== -1 || root.helpOpen || root.projectPickerOpen
      // First Escape backs out of Settings to the task list; a second one
      // (now that settingsView is false) closes the panel.
      onCloseRequested: {
        if (root.schedulePending) { root.cancelSchedule(); return }
        if (root.settingsView) root.settingsView = false
        else root.close()
      }
      // Tab walks the Settings focus chain while Settings is showing, and
      // cycles the quick-view tabs otherwise.
      onTabRequested: function(direction) {
        root.cancelSchedule()
        if (root.settingsView) root.moveSettingsFocus(direction)
        else root.cycleQuickView(direction)
      }
      onMoveRequested: function(dx, dy) {
        root.cancelSchedule()
        if (dy === 0) return
        if (root.settingsView) root.moveSettingsFocus(dy)
        else root.moveTaskCursor(dy)
      }
      // Enter fires returnRequested then activateRequested, back to back,
      // for the same keypress — returnRequested opens the task in the
      // browser and flags suppressNextActivate so the activateRequested
      // that immediately follows doesn't also complete it. Space fires only
      // activateRequested, so it still completes on its own.
      onReturnRequested: {
        root.cancelSchedule()
        if (root.settingsView) return
        root.suppressNextActivate = true
        root.openSelectedTaskInBrowser()
      }
      // PanelKeyCatcher intercepts Enter/Space before a focused Button ever
      // sees them (Keys.priority: BeforeItem consumes the event first), so
      // Settings has to explicitly re-trigger whichever control has focus.
      // TextFields aren't handled here — they're covered by the `blocked`
      // guard above instead, which lets Enter reach their own onAccepted.
      onActivateRequested: {
        if (root.suppressNextActivate) { root.suppressNextActivate = false; return }
        if (root.settingsView) { root.activateFocusedSettingsControl(); return }
        root.activateSelectedTask()
      }
      // "x" is this shell's established delete shortcut (see
      // Ui/PanelKeyCatcher.qml) — the physical Delete key has no printable
      // event.text so PanelKeyCatcher never sees it as a distinct key.
      onDeleteRequested: {
        // x answers the reschedule prompt's "no key" case as a cancel.
        if (root.schedulePending) { root.cancelSchedule(); return }
        if (!root.settingsView) root.requestDeleteSelected()
      }
      onTextKey: function(t) {
        if (root.schedulePending) { root.handleScheduleKey(t); return }
        if (t === "?") { root.helpOpen = !root.helpOpen; return }
        if (t === "r" || t === "R") { root.refresh(); return }
        if (t === "p" || t === "P") { root.settingsView = !root.settingsView; return }
        if (root.settingsView) {
          if (t === "t" || t === "T") root.openTodoistWebsite()
          return
        }
        if (t === "q" || t === "Q") { quickAddField.forceActiveFocus(); return }
        if (t === "e" || t === "E") { root.startEditSelectedTask(); return }
        if (t === "t" || t === "T") { root.selectQuickView("today"); return }
        if (t === "w" || t === "W") { root.selectQuickView("upcoming"); return }
        if (t === "i" || t === "I") { root.selectQuickView("inbox"); return }
        if (t === "a" || t === "A") { root.selectQuickView("all"); return }
        if (t === "g" || t === "G" || t === "#") { root.openProjectPicker("filter"); return }
        if (t === "m" || t === "M") { root.openProjectPicker("move"); return }
        if (t === "s" || t === "S") { root.startSchedule(); return }
        if (t === "u" || t === "U") { root.undoLastCompletion(); return }
        if (t >= "1" && t <= "4") root.setSelectedPriority(Number(t))
      }

      Flickable {
        id: scroll
        anchors.fill: parent
        contentWidth: width
        contentHeight: mainColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height

        Column {
          id: mainColumn
          width: parent.width
          // Matches the Wi-Fi panel's own flat top-level rhythm (Style
          // .space(12) for every section gap, not the smaller semantic
          // "lg" token) — that panel's spacing was the reference point for
          // fixing this one's cramped feel.
          spacing: Style.space(12)

          // ---- Header ---------------------------------------------------
          // Height comes from titleRow alone (not a Math.max of both
          // children) and actionsRow centers on that sibling directly,
          // rather than on the parent's own height — sizing a parent from a
          // child while anchoring that child back to the parent's center is
          // a classic Qt Quick binding-loop trap.
          Item {
            width: parent.width
            height: titleRow.implicitHeight

            // Icon beside a title+subtitle Column (not icon+title as one
            // Row with the subtitle spanning full width below both) — the
            // subtitle needs to sit directly under "Todoist" specifically,
            // not under the icon, same as the Wi-Fi panel's own header
            // (heroIcon beside heroLabels, not above it).
            Row {
              id: titleRow
              anchors.left: parent.left
              anchors.top: parent.top
              anchors.right: actionsRow.left
              anchors.rightMargin: Style.spacing.sm
              // Matches the Wi-Fi panel's own icon-to-title gap
              // (heroIcon → heroLabels leftMargin) literally — Style
              // .spacing.xs (3px) read as barely any margin at all next to
              // the now-bigger 24px icon.
              spacing: Style.space(14)

              TodoistIcon {
                id: headerIcon
                iconSize: Style.font.display
                color: root.contentForeground
                anchors.verticalCenter: parent.verticalCenter
              }

              Column {
                anchors.verticalCenter: parent.verticalCenter
                width: titleRow.width - headerIcon.width - titleRow.spacing
                spacing: 2

                Text {
                  text: "Todoist"
                  font.bold: true
                  font.family: root.contentFontFamily
                  font.pixelSize: Style.font.title
                  color: root.contentForeground
                }

                Text {
                  id: taskPhraseText
                  width: parent.width
                  visible: text !== ""
                  text: root.headerMeta
                  elide: Text.ElideRight
                  color: Qt.darker(root.contentForeground, 1.4)
                  font.family: root.contentFontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  font.letterSpacing: 1.2
                }
              }
            }

            Row {
              id: actionsRow
              anchors.right: parent.right
              anchors.verticalCenter: titleRow.verticalCenter
              spacing: Style.spacing.sm

              PanelActionButton {
                visible: root.apiToken !== "" && !root.settingsView
                iconText: "#"
                tooltipText: "Projects (g)"
                foreground: root.contentForeground
                onClicked: root.openProjectPicker("filter")
              }

              PanelActionButton {
                iconText: root.settingsView ? "✕" : "󰒓"
                tooltipText: root.settingsView ? "Close settings (Esc)" : "Settings (p)"
                foreground: root.contentForeground
                onClicked: root.settingsView = !root.settingsView
              }
            }
          }

          // ---- Stats grid, native-panel style (network panel's Ping/
          //      Packet Loss/IP/Gateway grid, GridLayout + right-aligned
          //      values, not a plain Grid — a plain Grid has no stretch
          //      behavior, which left the first pass hugging the left edge
          //      with dead space on the right). Every cell derives from
          //      state already fetched/computed elsewhere — no extra API
          //      calls.
          //
          //      Every cell gets an explicit, equal Layout.preferredWidth
          //      instead of Layout.fillWidth + GridLayout's own content-
          //      based auto-sizing — fillWidth let the VIEW column's width
          //      track quickViewShortLabel's text length ("TODAY"/"INBOX",
          //      5 chars, vs "ALL", 3), which shifted where every column
          //      after it landed depending on which tab was active. Same
          //      fixed-cellWidth technique already used for the tab
          //      ButtonGroup's wrapper sizing and barCountRow below —
          //      column widths now can't depend on any cell's content.
          GridLayout {
            id: statsGrid
            width: parent.width
            visible: root.headerStatsVisible
            height: visible ? implicitHeight : 0
            clip: true
            columns: 4
            columnSpacing: Style.space(20)
            rowSpacing: Style.spacing.labelGap

            readonly property real cellWidth: (width - columnSpacing * 3) / 4

            StatLabel { text: "TASKS"; Layout.preferredWidth: statsGrid.cellWidth }
            StatValue {
              Layout.preferredWidth: statsGrid.cellWidth
              horizontalAlignment: Text.AlignRight
              text: String(root.taskCount)
            }
            StatLabel { text: "OVERDUE"; Layout.preferredWidth: statsGrid.cellWidth }
            StatValue {
              Layout.preferredWidth: statsGrid.cellWidth
              horizontalAlignment: Text.AlignRight
              text: String(root.overdueCount)
              color: root.overdueCount > 0 ? Commons.Color.urgent : root.contentForeground
            }

            StatLabel { text: "VIEW"; Layout.preferredWidth: statsGrid.cellWidth }
            StatValue {
              Layout.preferredWidth: statsGrid.cellWidth
              horizontalAlignment: Text.AlignRight
              text: root.quickViewShortLabel
            }
            StatLabel { text: "SYNCED"; Layout.preferredWidth: statsGrid.cellWidth }
            StatValue {
              Layout.preferredWidth: statsGrid.cellWidth
              horizontalAlignment: Text.AlignRight
              text: root.syncedLabel
            }
          }

          PanelSeparator {
            foreground: root.contentForeground
          }

          // ---- Settings view ---------------------------------------------
          Column {
            id: settingsColumn
            width: parent.width
            visible: root.settingsView
            height: visible ? implicitHeight : 0
            spacing: Style.spacing.md

            PanelSectionHeader {
              text: "ACCOUNT"
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
            }

            Text {
              width: parent.width
              text: "Paste your Todoist personal API token — Todoist → Settings → Integrations → Developer."
              wrapMode: Text.WordWrap
              color: Qt.darker(root.contentForeground, 1.3)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.bodySmall
            }

            TextField {
              id: tokenField
              width: parent.width
              password: true
              activeFocusOnTab: false
              placeholderText: root.apiToken !== "" ? "Token saved — paste a new one to replace it" : "API token"
              text: root.tokenDraft
              onTextChanged: root.tokenDraft = text
              onAccepted: root.saveToken()
              // Tab/Backtab need the raw Keys.onPressed form, not the
              // Keys.onTabPressed/onBacktabPressed convenience handlers —
              // Qt Quick's TextInput has its own special native handling for
              // the Tab key that runs ahead of those convenience signals, so
              // they never actually fire here. Escape works fine as a
              // convenience handler (same gap quickAddField had: this field
              // having focus blocks PanelKeyCatcher, so Escape needs its own
              // handler here rather than falling through to onCloseRequested).
              Keys.onPressed: function(event) {
                if (event.key === Qt.Key_Tab) { root.moveSettingsFocus(1); event.accepted = true }
                else if (event.key === Qt.Key_Backtab) { root.moveSettingsFocus(-1); event.accepted = true }
              }
              Keys.onEscapePressed: root.settingsView = false
            }

            Row {
              spacing: Style.spacing.sm

              NavButton {
                id: saveTokenButton
                text: "Save token"
                enabled: root.tokenDraft.trim() !== ""
                onClicked: root.saveToken()
              }

              NavButton {
                id: removeTokenButton
                text: "Remove token"
                visible: root.apiToken !== ""
                onClicked: root.clearToken()
              }
            }

            PanelSeparator {
              foreground: root.contentForeground
            }

            PanelSectionHeader {
              text: "DEFAULT FILTER"
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
            }

            Text {
              width: parent.width
              text: "Todoist filter syntax (e.g. \"today | overdue\", \"#Work & !subtask\") — applied as the \"custom\" view."
              wrapMode: Text.WordWrap
              color: Qt.darker(root.contentForeground, 1.3)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.bodySmall
            }

            Row {
              width: parent.width
              spacing: Style.spacing.sm

              TextField {
                id: filterField
                width: parent.width - filterApplyButton.width - Style.spacing.sm
                activeFocusOnTab: false
                text: root.filterQuery
                onAccepted: root.applyFilter(text)
                Keys.onPressed: function(event) {
                  if (event.key === Qt.Key_Tab) { root.moveSettingsFocus(1); event.accepted = true }
                  else if (event.key === Qt.Key_Backtab) { root.moveSettingsFocus(-1); event.accepted = true }
                }
                Keys.onEscapePressed: root.settingsView = false
              }

              NavButton {
                id: filterApplyButton
                text: "Apply"
                onClicked: root.applyFilter(filterField.text)
              }
            }

            PanelSeparator {
              foreground: root.contentForeground
            }

            PanelSectionHeader {
              text: "BAR COUNT"
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
            }

            Text {
              width: parent.width
              text: "Show a task count on the bar icon, independent of whichever tab the popup itself is on."
              wrapMode: Text.WordWrap
              color: Qt.darker(root.contentForeground, 1.3)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.bodySmall
            }

            // Explicit even cellWidth (not natural button width) — a plain
            // Row of 4 labeled buttons has already overflowed this panel at
            // narrow widths once before (General/Advanced, v1.10); this is
            // the same fixed-cell technique the Wi-Fi panel's own DNS
            // Provider pill row uses to guarantee it never does.
            Row {
              id: barCountRow
              width: parent.width
              clip: true
              spacing: Style.spacing.sm

              readonly property real cellWidth: (width - spacing * 3) / 4

              NavButton {
                id: barCountHideButton
                width: barCountRow.cellWidth
                text: "Hide"
                selected: root.barCountMode === "hide"
                onClicked: root.setBarCountMode("hide")
              }

              NavButton {
                id: barCountTodayButton
                width: barCountRow.cellWidth
                text: "Today"
                selected: root.barCountMode === "today"
                onClicked: root.setBarCountMode("today")
              }

              NavButton {
                id: barCountInboxButton
                width: barCountRow.cellWidth
                text: "Inbox"
                selected: root.barCountMode === "inbox"
                onClicked: root.setBarCountMode("inbox")
              }

              NavButton {
                id: barCountAllButton
                width: barCountRow.cellWidth
                text: "All"
                selected: root.barCountMode === "all"
                onClicked: root.setBarCountMode("all")
              }
            }

            PanelSeparator {
              foreground: root.contentForeground
            }

            Column {
              width: parent.width
              spacing: Style.spacing.sm

              PanelSectionHeader {
                text: "KEYBOARD SHORTCUT"
                foreground: root.contentForeground
                fontFamily: root.contentFontFamily
              }

              Text {
                width: parent.width
                text: root.keybindCombo !== "" ? ("Current: " + root.keybindCombo) : "No shortcut set."
                color: Qt.darker(root.contentForeground, 1.3)
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.bodySmall
              }

              Row {
                visible: !root.recordingKeybind
                spacing: Style.spacing.sm

                NavButton {
                  id: keybindDefaultButton
                  text: "Ctrl+Super+Y"
                  selected: root.keybindCombo === "CTRL + SUPER + Y"
                  enabled: root.keybindApplyStatus !== "applying" && root.keybindCombo !== "CTRL + SUPER + Y"
                  onClicked: root.applyKeybindCombo("CTRL + SUPER + Y")
                }

                NavButton {
                  id: recordCustomButton
                  text: "Record custom…"
                  enabled: root.keybindApplyStatus !== "applying"
                  onClicked: root.startRecordingKeybind()
                }

                NavButton {
                  id: removeKeybindButton
                  text: "Remove"
                  visible: root.keybindCombo !== ""
                  enabled: root.keybindApplyStatus !== "applying"
                  onClicked: root.removeKeybindCombo()
                }
              }

              Column {
                visible: root.recordingKeybind
                width: parent.width
                spacing: Style.spacing.xs

                Rectangle {
                  width: parent.width
                  height: Style.spacing.controlHeight + Style.spacing.sm * 2
                  radius: Style.cornerRadius
                  color: Style.hoverFillFor(root.contentForeground, Commons.Color.accent)
                  border.width: 1
                  border.color: Qt.rgba(root.contentForeground.r, root.contentForeground.g, root.contentForeground.b, 0.4)

                  Text {
                    anchors.centerIn: parent
                    text: root.pendingKeybindCombo !== "" ? root.pendingKeybindCombo : "Press a shortcut…"
                    color: root.contentForeground
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.body
                  }

                  Item {
                    id: keybindRecorder
                    anchors.fill: parent
                    focus: root.recordingKeybind
                    Keys.onPressed: function(event) { root.handleKeybindRecordKey(event) }
                  }
                }

                Text {
                  width: parent.width
                  text: root.keybindRecordError !== "" ? root.keybindRecordError : "Hold your modifiers and press a key. Esc cancels."
                  color: root.keybindRecordError !== "" ? Commons.Color.urgent : Qt.darker(root.contentForeground, 1.4)
                  wrapMode: Text.WordWrap
                  font.family: root.contentFontFamily
                  font.pixelSize: Style.font.caption
                }

                Row {
                  spacing: Style.spacing.sm

                  NavButton {
                    id: applyKeybindButton
                    text: "Apply"
                    enabled: root.pendingKeybindCombo !== "" && root.keybindApplyStatus !== "applying"
                    onClicked: root.applyKeybindCombo(root.pendingKeybindCombo)
                  }

                  NavButton {
                    id: cancelKeybindButton
                    text: "Cancel"
                    onClicked: root.cancelRecordingKeybind()
                  }
                }
              }

              Text {
                visible: root.keybindApplyStatus === "error"
                width: parent.width
                text: root.keybindApplyError
                color: Commons.Color.urgent
                wrapMode: Text.WordWrap
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.bodySmall
              }

              Text {
                width: parent.width
                text: "Applies immediately by editing ~/.config/hypr/bindings.lua (backed up first) and reloading Hyprland. Any error rolls the change back automatically."
                color: Qt.darker(root.contentForeground, 1.5)
                wrapMode: Text.WordWrap
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.caption
              }
            }

            PanelSeparator {
              foreground: root.contentForeground
            }

            Column {
              width: parent.width
              spacing: Style.spacing.sm

              PanelSectionHeader {
                text: "GENERAL"
                foreground: root.contentForeground
                fontFamily: root.contentFontFamily
              }

              Column {
                width: parent.width
                spacing: Style.spacing.xs

                NavButton {
                  id: refreshNowButton
                  width: parent.width
                  leftAlign: true
                  bordered: true
                  text: root.loading ? "Refreshing…" : "Refresh now (r)"
                  enabled: root.apiToken !== "" && !root.loading
                  onClicked: root.refresh()
                }

                NavButton {
                  id: openTodoistButton
                  width: parent.width
                  leftAlign: true
                  bordered: true
                  text: "Open Todoist (t)"
                  onClicked: root.openTodoistWebsite()
                }

                NavButton {
                  id: keyboardShortcutsButton
                  width: parent.width
                  leftAlign: true
                  bordered: true
                  text: "Keyboard shortcuts (?)"
                  onClicked: root.helpOpen = true
                }

                NavButton {
                  id: showTaskMetaButton
                  width: parent.width
                  leftAlign: true
                  bordered: true
                  selected: root.showTaskMeta
                  text: "Show #project & @labels: " + (root.showTaskMeta ? "On" : "Off")
                  onClicked: root.setShowTaskMeta(!root.showTaskMeta)
                }

                NavButton {
                  id: showHeaderQuipsButton
                  width: parent.width
                  leftAlign: true
                  bordered: true
                  selected: root.showHeaderQuips
                  text: "Rotating status phrases: " + (root.showHeaderQuips ? "On" : "Off")
                  onClicked: root.setShowHeaderQuips(!root.showHeaderQuips)
                }
              }
            }

            PanelSeparator {
              foreground: root.contentForeground
            }

            Column {
              width: parent.width
              spacing: Style.spacing.sm

              PanelSectionHeader {
                text: "ADVANCED"
                foreground: root.contentForeground
                fontFamily: root.contentFontFamily
              }

              Text {
                width: parent.width
                text: "Popup size — fixed regardless of task count; content scrolls instead of resizing the panel."
                wrapMode: Text.WordWrap
                color: Qt.darker(root.contentForeground, 1.3)
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.bodySmall
              }

              Column {
                width: parent.width
                spacing: Style.spacing.xs

                Item {
                  width: parent.width
                  height: Math.max(widthLabelText.implicitHeight, widthButtonsRow.implicitHeight) + Style.spacing.sm * 2

                  BorderSurface {
                    anchors.fill: parent
                    radius: Style.cornerRadius
                    color: "transparent"
                    borderSpec: Border.controlSpec("normal", root.contentForeground, Commons.Color.accent)
                  }

                  Text {
                    id: widthLabelText
                    text: "Width  " + root.panelWidth + "px"
                    color: root.contentForeground
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.body
                    anchors.left: parent.left
                    anchors.leftMargin: Style.spacing.sm
                    anchors.verticalCenter: parent.verticalCenter
                  }

                  Row {
                    id: widthButtonsRow
                    spacing: Style.spacing.xs
                    anchors.right: parent.right
                    anchors.rightMargin: Style.spacing.sm
                    anchors.verticalCenter: parent.verticalCenter

                    NavActionButton {
                      id: widthMinusButton
                      iconText: "−"
                      foreground: root.contentForeground
                      onClicked: root.setPanelWidth(root.panelWidth - 20)
                    }

                    NavActionButton {
                      id: widthPlusButton
                      iconText: "+"
                      foreground: root.contentForeground
                      onClicked: root.setPanelWidth(root.panelWidth + 20)
                    }
                  }
                }

                Item {
                  width: parent.width
                  height: Math.max(heightLabelText.implicitHeight, heightButtonsRow.implicitHeight) + Style.spacing.sm * 2

                  BorderSurface {
                    anchors.fill: parent
                    radius: Style.cornerRadius
                    color: "transparent"
                    borderSpec: Border.controlSpec("normal", root.contentForeground, Commons.Color.accent)
                  }

                  Text {
                    id: heightLabelText
                    text: "Height  " + root.panelHeight + "px"
                    color: root.contentForeground
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.body
                    anchors.left: parent.left
                    anchors.leftMargin: Style.spacing.sm
                    anchors.verticalCenter: parent.verticalCenter
                  }

                  Row {
                    id: heightButtonsRow
                    spacing: Style.spacing.xs
                    anchors.right: parent.right
                    anchors.rightMargin: Style.spacing.sm
                    anchors.verticalCenter: parent.verticalCenter

                    NavActionButton {
                      id: heightMinusButton
                      iconText: "−"
                      foreground: root.contentForeground
                      onClicked: root.setPanelHeight(root.panelHeight - 20)
                    }

                    NavActionButton {
                      id: heightPlusButton
                      iconText: "+"
                      foreground: root.contentForeground
                      onClicked: root.setPanelHeight(root.panelHeight + 20)
                    }
                  }
                }
              }
            }
          }

          // ---- Task list view ---------------------------------------------
          Column {
            id: taskColumn
            width: parent.width
            visible: !root.settingsView
            height: visible ? implicitHeight : 0
            spacing: Style.spacing.md

            Row {
              width: parent.width
              clip: true
              spacing: Style.spacing.sm

              TextField {
                id: quickAddField
                width: parent.width - addButton.width - Style.spacing.sm
                enabled: root.apiToken !== ""
                placeholderText: "Add a task… (p1, #Project, tomorrow at 5pm)"
                text: root.quickAddText
                onTextChanged: root.quickAddText = text
                onAccepted: root.submitQuickAdd()
                onActiveFocusChanged: if (activeFocus) root.ensureLabelNames()
                // Escape here just leaves the field (back to normal keyboard
                // nav) rather than falling through to the panel's own
                // Escape, which would otherwise do nothing while blocked.
                Keys.onEscapePressed: keyCatcher.forceActiveFocus()
              }

              Button {
                id: addButton
                text: root.quickAddSubmitting ? "Adding…" : "Add"
                enabled: root.apiToken !== "" && !root.quickAddSubmitting && root.quickAddText.trim() !== ""
                onClicked: root.submitQuickAdd()
              }
            }

            // What Todoist is about to parse out of the quick-add text, built
            // locally (Model.quickAddPreview) so typing costs no requests.
            // Unknown #project / @label tokens are dimmed: Todoist leaves
            // an unknown #word in the title, and creates unknown labels.
            Flow {
              width: parent.width
              visible: root.quickAddText.trim() !== ""
              height: visible ? implicitHeight : 0
              spacing: Style.spacing.sm

              Repeater {
                model: root.quickAddPreviewParts
                delegate: Text {
                  required property var modelData
                  text: modelData.kind === "due" ? ("Due " + modelData.text) : modelData.text
                  textFormat: Text.PlainText
                  opacity: modelData.unknown ? 0.5 : 1.0
                  font.strikeout: modelData.kind === "project" && modelData.unknown === true
                  color: modelData.kind === "priority"
                    ? (modelData.level === 1 ? "#eb5757" : modelData.level === 2 ? "#f2b84b" : modelData.level === 3 ? "#4a90d2" : Qt.darker(root.contentForeground, 1.3))
                    : Qt.darker(root.contentForeground, 1.3)
                  font.family: root.contentFontFamily
                  font.pixelSize: Style.font.caption
                }
              }
            }

            // Native segmented control (same shared component the built-in
            // panels use, e.g. wifi's DNS-provider chips). Tab/Shift+Tab
            // still cycles views through PanelKeyCatcher's own handling
            // (onTabRequested -> cycleQuickView(), Panel.qml's
            // PanelKeyCatcher block) rather than real Qt focus traversal —
            // focusable: false keeps this control out of that focus chain
            // entirely so it can't double-handle Tab or steal activeFocus
            // from keyCatcher.
            ButtonGroup {
              width: parent.width
              visible: root.apiToken !== ""
              height: visible ? implicitHeight : 0
              clip: true
              focusable: false
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
              options: [
                { value: "today", label: "Today" },
                { value: "upcoming", label: "Week" },
                { value: "inbox", label: "Inbox" },
                { value: "all", label: "All" }
              ]
              value: root.quickView
              onChanged: function(v) { root.selectQuickView(v) }
            }

            PanelSeparator {
              foreground: root.contentForeground
            }

            PanelSectionHeader {
              // The Today view splits into its own OVERDUE/TODAY row-anchored
              // headers below instead of one generic label up here.
              visible: root.apiToken !== "" && !root.viewHasSections
              height: visible ? implicitHeight : 0
              text: root.quickViewLabel
              foreground: root.contentForeground
              fontFamily: root.contentFontFamily
            }

            Text {
              visible: root.statusText !== ""
              height: visible ? implicitHeight : 0
              width: parent.width
              text: root.statusText
              textFormat: Text.PlainText
              elide: Text.ElideRight
              color: root.schedulePending ? Commons.Color.accent : Qt.darker(root.contentForeground, 1.2)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.caption
            }

            ListView {
              id: taskListView
              width: parent.width
              height: Math.min(contentHeight, Style.space(320))
              spacing: Style.spacing.sm
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              interactive: contentHeight > height
              model: root.tasks
              currentIndex: root.selectedTaskIndex

              delegate: Item {
                id: delegateItem
                required property var modelData
                required property int index
                readonly property string sectionTitle: root.taskSectionTitle(index)
                width: taskListView.width
                height: delegateColumn.implicitHeight

                Column {
                  id: delegateColumn
                  width: parent.width
                  spacing: Style.spacing.sm

                  PanelSeparator {
                    visible: delegateItem.index > 0 && delegateItem.sectionTitle !== ""
                    height: visible ? implicitHeight : 0
                    foreground: root.contentForeground
                  }

                  PanelSectionHeader {
                    visible: delegateItem.sectionTitle !== ""
                    height: visible ? implicitHeight : 0
                    text: delegateItem.sectionTitle
                    foreground: root.contentForeground
                    fontFamily: root.contentFontFamily
                  }

                  TaskRow {
                    id: delegateRow
                    width: parent.width
                    task: delegateItem.modelData
                    rowIndex: delegateItem.index
                    hasCursor: root.taskCursorActive && delegateItem.index === root.selectedTaskIndex
                  }
                }
              }
            }

            Text {
              // Only shown for the initial fetch on an empty list — a
              // background/periodic refresh of an already-populated list
              // stays quiet rather than growing the panel with a redundant
              // "Loading…" row underneath tasks that are already showing.
              visible: root.loading && root.tasks.length === 0
              height: visible ? implicitHeight : 0
              width: parent.width
              text: "Loading…"
              color: Qt.darker(root.contentForeground, 1.3)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.bodySmall
            }

            Text {
              visible: !root.loading && root.tasks.length === 0 && root.errorText === "" && root.apiToken !== ""
              height: visible ? implicitHeight : 0
              width: parent.width
              text: root.emptyStateMessage
              color: Qt.darker(root.contentForeground, 1.3)
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.bodySmall
            }

            Text {
              visible: root.errorText !== ""
              height: visible ? implicitHeight : 0
              width: parent.width
              text: root.errorText
              textFormat: Text.PlainText
              color: Commons.Color.urgent
              wrapMode: Text.WordWrap
              font.family: root.contentFontFamily
              font.pixelSize: Style.font.bodySmall
            }
          }
        }
      }

      // Overlay, declared after Flickable so it paints on top of it.
      ConfirmDialog {
        id: confirmDialog
        anchors.fill: parent
        message: "Delete \"" + root.pendingDeleteTaskContent + "\"?"
        confirmText: "Delete"
        background: Commons.Color.popups.background
        foreground: root.contentForeground
        onCanceled: root.cancelDeleteTask()
        onConfirmed: root.confirmDeleteTask()

        Item {
          anchors.fill: parent
          focus: confirmDialog.opened
          Keys.onPressed: function(event) {
            confirmDialog.handleKey(event)
            event.accepted = true
          }
        }
      }

      // Project picker: type to filter, ↑/↓ to move, Enter to pick, Esc to
      // close. Filters the list (g / #) or moves the selected task (m).
      Item {
        id: projectPicker
        anchors.fill: parent
        visible: root.projectPickerOpen

        Rectangle {
          anchors.fill: parent
          color: Util.alpha(Commons.Color.background, 0.75)

          MouseArea {
            anchors.fill: parent
            onClicked: root.closeProjectPicker()
          }

          BorderSurface {
            id: pickerCard
            anchors.centerIn: parent
            width: Math.min(parent.width - Style.space(24), Style.space(320))
            height: Math.min(parent.height - Style.space(24), Style.space(380))
            color: Commons.Color.popups.background
            borderSpec: Border.flat(Commons.Color.accent, Style.normalBorderWidth)
            radius: Style.cornerRadius
            padding: Style.space(14)

            MouseArea {
              anchors.fill: parent
              onClicked: {}
            }

            Column {
              id: pickerColumn
              anchors.fill: parent
              anchors.topMargin: pickerCard.contentTopInset
              anchors.rightMargin: pickerCard.contentRightInset
              anchors.bottomMargin: pickerCard.contentBottomInset
              anchors.leftMargin: pickerCard.contentLeftInset
              spacing: Style.spacing.sm

              Text {
                text: root.projectPickerMode === "move" ? "Move task to…" : "Go to project"
                font.bold: true
                color: root.contentForeground
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.title
              }

              Text {
                width: parent.width
                text: root.projectPickerQuery !== "" ? root.projectPickerQuery : "Type to filter · ↑/↓ · Enter"
                textFormat: Text.PlainText
                elide: Text.ElideRight
                opacity: root.projectPickerQuery !== "" ? 1.0 : 0.6
                color: root.contentForeground
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.bodySmall
              }

              PanelSeparator {
                foreground: root.contentForeground
              }

              Text {
                visible: root.projectPickerResults.length === 0
                width: parent.width
                text: root.projects.length === 0 ? "Loading projects…" : "No matching project."
                color: Qt.darker(root.contentForeground, 1.3)
                font.family: root.contentFontFamily
                font.pixelSize: Style.font.bodySmall
              }

              ListView {
                id: pickerList
                width: parent.width
                height: parent.height - y
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                model: root.projectPickerResults
                currentIndex: root.projectPickerIndex
                onCurrentIndexChanged: positionViewAtIndex(currentIndex, ListView.Contain)

                delegate: Item {
                  id: pickerRow
                  required property var modelData
                  required property int index
                  width: pickerList.width
                  height: pickerText.implicitHeight + Style.spacing.sm * 2

                  Rectangle {
                    anchors.fill: parent
                    radius: Style.cornerRadius
                    visible: pickerRow.index === root.projectPickerIndex
                    color: Style.hoverFillFor(root.contentForeground, Commons.Color.accent)
                  }

                  Text {
                    id: pickerText
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.leftMargin: Style.spacing.sm + pickerRow.modelData.depth * Style.space(12)
                    anchors.rightMargin: Style.spacing.sm
                    text: "#" + pickerRow.modelData.name
                    textFormat: Text.PlainText
                    elide: Text.ElideRight
                    font.bold: root.projectPickerMode === "filter" && root.quickView === "project"
                      && pickerRow.modelData.id === root.projectFilterId
                    color: root.contentForeground
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.body
                  }

                  MouseArea {
                    anchors.fill: parent
                    onClicked: root.chooseProject(pickerRow.modelData)
                  }
                }
              }
            }
          }

          Item {
            id: projectPickerKeys
            anchors.fill: parent
            focus: root.projectPickerOpen
            Keys.onPressed: function(event) {
              root.handleProjectPickerKey(event)
              event.accepted = true
            }
          }
        }
      }

      // Shortcuts help, toggled by "?" or the header's "?" button. Declared
      // last so it paints above everything, including the confirm dialog.
      Item {
        id: helpOverlay
        anchors.fill: parent
        visible: root.helpOpen

        Rectangle {
          anchors.fill: parent
          color: Util.alpha(Commons.Color.background, 0.75)

          MouseArea {
            anchors.fill: parent
            onClicked: root.helpOpen = false
          }

          BorderSurface {
            id: helpCard
            anchors.centerIn: parent
            // Content insets (border + padding) aren't applied to children
            // automatically — they're exposed as contentXInset properties
            // that have to be applied by hand, same as Ui/ConfirmDialog.qml
            // does. Skipping that the first time round is what pushed text
            // right up against (and past) the border.
            width: Math.min(parent.width - Style.space(24), Style.space(340))
            height: Math.min(parent.height - Style.space(24),
              helpCard.contentTopInset + helpCard.contentBottomInset + helpColumn.implicitHeight + Style.space(8))
            color: Commons.Color.popups.background
            borderSpec: Border.flat(Commons.Color.accent, Style.normalBorderWidth)
            radius: Style.cornerRadius
            padding: Style.space(16)

            MouseArea {
              anchors.fill: parent
              onClicked: {}
            }

            Item {
              anchors.fill: parent
              anchors.topMargin: helpCard.contentTopInset
              anchors.rightMargin: helpCard.contentRightInset
              anchors.bottomMargin: helpCard.contentBottomInset
              anchors.leftMargin: helpCard.contentLeftInset

              Flickable {
                anchors.fill: parent
                contentWidth: width
                contentHeight: helpColumn.implicitHeight
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                interactive: contentHeight > height

                Column {
                  id: helpColumn
                  width: parent.width
                  spacing: Style.spacing.sm

                  Text {
                    text: "Keyboard shortcuts"
                    font.bold: true
                    color: root.contentForeground
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.title
                  }

                  Text {
                    width: parent.width
                    wrapMode: Text.WordWrap
                    color: root.contentForeground
                    font.family: root.contentFontFamily
                    font.pixelSize: Style.font.bodySmall
                    text: "Tab / Shift+Tab — cycle Today → Week → Inbox → All\n"
                      + "t / w / i / a — jump to Today / Week / Inbox / All\n"
                      + "g or # — go to a project\n"
                      + "p — toggle Settings\n"
                      + "↑/↓ or k/j — move task selection\n"
                      + "Enter — open task on Todoist\n"
                      + "Space — complete task\n"
                      + "u — undo last completion\n"
                      + "1–4 — set priority p1–p4\n"
                      + "s then t/m/w/n — reschedule: today, tomorrow, next week, no date\n"
                      + "m — move task to another project\n"
                      + "e — edit task title\n"
                      + "x — delete task\n"
                      + "q — focus Add-a-task\n"
                      + "r — refresh\n"
                      + "Escape — back / close\n"
                      + "? — toggle this help"
                  }
                }
              }
            }
          }

          Item {
            anchors.fill: parent
            focus: root.helpOpen
            Keys.onEscapePressed: root.helpOpen = false
            Keys.onPressed: function(event) {
              if (event.text === "?") { root.helpOpen = false; event.accepted = true }
            }
          }
        }
      }
    }
  }
}
