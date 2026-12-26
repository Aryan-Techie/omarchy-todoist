// Pure data helpers for the Todoist panel: response shaping, sorting, and
// error-message translation. No QML/Qt types here so this stays testable on
// its own — the panel owns everything stateful (curl processes, settings
// file, UI).

function safeTrim(value) {
  return String(value === undefined || value === null ? "" : value).trim()
}

// Todoist filter query (e.g. "today | overdue"). Falls back to the default
// due/overdue view whenever the user clears the field.
function sanitizeFilter(filter) {
  var trimmed = safeTrim(filter)
  return trimmed === "" ? "today | overdue" : trimmed
}

function pad2(n) {
  return n < 10 ? "0" + n : String(n)
}

// due.date is either a plain "YYYY-MM-DD" or a full ISO timestamp depending
// on whether the task has a time component. The first 10 characters are the
// date either way.
function isoDatePrefix(dateStr) {
  var s = String(dateStr || "")
  return s.length >= 10 ? s.substring(0, 10) : s
}

function todayIsoDate() {
  var now = new Date()
  return now.getFullYear() + "-" + pad2(now.getMonth() + 1) + "-" + pad2(now.getDate())
}

// Prefers Todoist's own human phrasing ("tomorrow at 10:00") and only falls
// back to the raw date when a task has a due date but no string form.
function taskDueLabel(task) {
  if (!task || !task.due) return ""
  return task.due.string || isoDatePrefix(task.due.date)
}

// "#Project  @label1 @label2" line shown under the due date. projectName is
// looked up by the caller (task only carries project_id) and omitted when
// unknown; labels come straight off the task, Todoist's API already gives
// them as name strings rather than ids.
function taskMetaLabel(task, projectName) {
  if (!task) return ""
  var parts = []
  if (projectName) parts.push("#" + projectName)
  var labels = task.labels || []
  for (var i = 0; i < labels.length; i++) parts.push("@" + labels[i])
  return parts.join("  ")
}

function taskIsOverdue(task) {
  if (!task || !task.due || !task.due.date) return false
  return isoDatePrefix(task.due.date) < todayIsoDate()
}

// Overdue/due-soonest first, undated tasks last; priority breaks ties within
// the same date, then content for a stable order.
function sortedTasks(tasks) {
  var list = (tasks || []).slice()
  list.sort(function(a, b) {
    var aDue = a && a.due && a.due.date ? isoDatePrefix(a.due.date) : ""
    var bDue = b && b.due && b.due.date ? isoDatePrefix(b.due.date) : ""
    if (aDue !== bDue) {
      if (aDue === "") return 1
      if (bDue === "") return -1
      return aDue < bDue ? -1 : 1
    }

    var aPriority = a && typeof a.priority === "number" ? a.priority : 1
    var bPriority = b && typeof b.priority === "number" ? b.priority : 1
    if (aPriority !== bPriority) return bPriority - aPriority

    var aContent = (a && a.content) || ""
    var bContent = (b && b.content) || ""
    return aContent < bContent ? -1 : (aContent > bContent ? 1 : 0)
  })
  return list
}

// Heuristic only — Quick Add's own NLP (see /tasks/quick) does the real
// parsing server-side. This just decides whether *we* should tack on
// " today" before sending, so a bare "Buy milk" defaults to due today
// instead of no due date, without stomping on a date the user already typed
// ("tomorrow", "next Monday", "3/5", "at 5pm", a deadline in {}, etc.).
var DUE_HINT_RE = /\b(today|tonight|tomorrow|tmrw|tom|next|mon|tue|wed|thu|fri|sat|sun|monday|tuesday|wednesday|thursday|friday|saturday|sunday|jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\b|\d{1,2}[\/\-]\d{1,2}|\d{1,2}\s*(am|pm)\b|\bat\s+\d|\bin\s+\d+\s*(day|week|hour|min)|\{[^}]*\}/i

function quickAddHasDueHint(text) {
  return DUE_HINT_RE.test(text)
}

// /tasks/quick only applies a label when "@word" is its whole name, and stops
// reading at the first space, so labels like "PM 🇿🇦" can't be typed at all.
// Matches each "@word" the way the app's autocomplete does: case-insensitive,
// an exact name first, then the first label whose name starts with the word.
// Matched words are taken out of the text so the caller can set the labels
// on the created task; unmatched ones stay for Todoist to handle as before.
function resolveQuickAddLabels(text, labelNames) {
  var names = labelNames || []
  var kept = []
  var labels = []
  var words = String(text || "").split(" ")
  for (var i = 0; i < words.length; i++) {
    var word = words[i]
    var query = word.charAt(0) === "@" ? word.substring(1).toLowerCase() : ""
    var match = ""
    for (var j = 0; query !== "" && match === "" && j < names.length; j++)
      if (names[j].toLowerCase() === query) match = names[j]
    for (var k = 0; query !== "" && match === "" && k < names.length; k++)
      if (names[k].toLowerCase().indexOf(query) === 0) match = names[k]
    if (match === "") { kept.push(word); continue }
    if (labels.indexOf(match) === -1) labels.push(match)
    // The full name typed out ("@PM 🇿🇦") spans several words; drop them all.
    var extra = match.split(" ").length - 1
    if (extra > 0 && words.slice(i, i + extra + 1).join(" ").substring(1).toLowerCase() === match.toLowerCase())
      i += extra
  }
  return { text: kept.join(" ").replace(/\s+/g, " ").trim(), labels: labels }
}

// ---- Pagination. Every list endpoint (tasks, tasks/filter, projects) is
//      cursor-paginated with a default page of 50, so a plain request
//      silently stops at 50 items. Ask for the 200 maximum and follow
//      next_cursor until it runs out.
function pagedUrl(url, cursor) {
  var sep = String(url).indexOf("?") === -1 ? "?" : "&"
  var next = url + sep + "limit=200"
  if (cursor) next += "&cursor=" + encodeURIComponent(cursor)
  return next
}

function isoFromDate(d) {
  return d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate())
}

function addDaysIso(iso, days) {
  var parts = String(iso).split("-")
  var d = new Date(Number(parts[0]), Number(parts[1]) - 1, Number(parts[2]))
  d.setDate(d.getDate() + days)
  return isoFromDate(d)
}

var WEEKDAYS = ["SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"]
var MONTHS = ["JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"]

// Section label for one due date in the Upcoming view: TODAY, TOMORROW,
// then "MON 29 DEC" style for the rest of the week.
function dateSectionLabel(iso, todayIso) {
  if (!iso) return "NO DATE"
  if (iso < todayIso) return "OVERDUE"
  if (iso === todayIso) return "TODAY"
  if (iso === addDaysIso(todayIso, 1)) return "TOMORROW"
  var parts = String(iso).split("-")
  var d = new Date(Number(parts[0]), Number(parts[1]) - 1, Number(parts[2]))
  return WEEKDAYS[d.getDay()] + " " + d.getDate() + " " + MONTHS[d.getMonth()]
}

// Which row-anchored section a task belongs to in a given view. Rows are
// already sorted so every section is contiguous; the panel draws a header
// wherever this key changes between neighbours. "" means the view has no
// sections at all.
function sectionKey(task, view, todayIso) {
  if (!task) return ""
  var iso = task.due && task.due.date ? isoDatePrefix(task.due.date) : ""
  if (view === "today") return iso !== "" && iso < todayIso ? "OVERDUE" : "TODAY"
  if (view === "upcoming") return dateSectionLabel(iso, todayIso)
  if (view === "all") return "P:" + (task.project_id || "")
  return ""
}

// Projects in sidebar order: Inbox first, then each top-level project
// followed by its sub-projects (depth-first by child_order). Returns
// [{ id, name, depth, isInbox, color }].
function orderedProjects(projects) {
  var list = (projects || []).filter(function(p) { return p && !p.is_archived && !p.is_deleted })
  var byParent = {}
  for (var i = 0; i < list.length; i++) {
    var key = list[i].parent_id || ""
    if (!byParent[key]) byParent[key] = []
    byParent[key].push(list[i])
  }
  for (var k in byParent) byParent[k].sort(function(a, b) { return (a.child_order || 0) - (b.child_order || 0) })
  var out = []
  var seen = {}
  function walk(parentId, depth) {
    var kids = byParent[parentId] || []
    for (var j = 0; j < kids.length; j++) {
      var p = kids[j]
      if (seen[p.id]) continue
      seen[p.id] = true
      out.push({ id: p.id, name: p.name || "", depth: depth, isInbox: !!p.inbox_project, color: p.color || "" })
      walk(p.id, depth + 1)
    }
  }
  walk("", 0)
  // Orphans (parent archived or not returned) still deserve a row.
  for (var m = 0; m < list.length; m++)
    if (!seen[list[m].id]) out.push({ id: list[m].id, name: list[m].name || "", depth: 0, isInbox: !!list[m].inbox_project, color: list[m].color || "" })
  out.sort(function(a, b) { return (b.isInbox ? 1 : 0) - (a.isInbox ? 1 : 0) })
  return out
}

// Case-insensitive substring filter for the project picker, keeping order.
function filterProjects(ordered, query) {
  var q = safeTrim(query).toLowerCase()
  if (q === "") return ordered || []
  return (ordered || []).filter(function(p) { return p.name.toLowerCase().indexOf(q) !== -1 })
}

// All view: grouped by project in sidebar order. Array.sort isn't
// guaranteed stable everywhere, so the incoming (date-sorted) position is
// the explicit tiebreak.
function groupByProject(tasks, ordered) {
  var rank = {}
  for (var i = 0; i < (ordered || []).length; i++) rank[ordered[i].id] = i
  var list = (tasks || []).map(function(t, idx) { return { t: t, idx: idx } })
  list.sort(function(a, b) {
    var ra = rank[a.t.project_id] !== undefined ? rank[a.t.project_id] : 1e6
    var rb = rank[b.t.project_id] !== undefined ? rank[b.t.project_id] : 1e6
    return ra !== rb ? ra - rb : a.idx - b.idx
  })
  return list.map(function(x) { return x.t })
}

// ---- Quick add preview. Todoist has no parse-only endpoint (/tasks/quick
//      always creates the task), so this mirrors its rules locally and
//      costs no requests: p1-p4, #Project (one word, matched to a real
//      project), @labels (same matching as resolveQuickAddLabels), and the
//      first natural-language date phrase. The server still does the real
//      parsing; this only shows what's about to happen.
function quickAddPreview(text, projects, labelNames) {
  var raw = safeTrim(text)
  if (raw === "") return []
  var parts = []

  var resolved = resolveQuickAddLabels(raw, labelNames)
  var rest = resolved.text
  var words = rest.split(" ")

  var dueMatch = DUE_HINT_RE.exec(rest)
  if (dueMatch) {
    // From the first date-ish word to the next #/@/pN token (or the end).
    var start = rest.lastIndexOf(" ", dueMatch.index) + 1
    var tail = rest.substring(start).split(" ")
    var phrase = []
    for (var i = 0; i < tail.length; i++) {
      if (/^[#@]/.test(tail[i]) || /^p[1-4]$/i.test(tail[i])) break
      phrase.push(tail[i])
    }
    parts.push({ kind: "due", text: phrase.join(" ") || dueMatch[0] })
  } else {
    parts.push({ kind: "due", text: "today" })
  }

  for (var w = 0; w < words.length; w++) {
    var pm = /^p([1-4])$/i.exec(words[w])
    if (pm) { parts.push({ kind: "priority", text: "p" + pm[1], level: Number(pm[1]) }); break }
  }

  for (var x = 0; x < words.length; x++) {
    if (words[x].charAt(0) !== "#" || words[x].length < 2) continue
    var want = words[x].substring(1).toLowerCase()
    var found = ""
    var list = projects || []
    for (var y = 0; y < list.length && found === ""; y++)
      if (list[y].name.toLowerCase().replace(/\s+/g, "") === want) found = list[y].name
    parts.push(found !== "" ? { kind: "project", text: "#" + found } : { kind: "project", text: words[x], unknown: true })
    break
  }

  for (var l = 0; l < resolved.labels.length; l++) parts.push({ kind: "label", text: "@" + resolved.labels[l] })
  for (var z = 0; z < words.length; z++)
    if (/^@\S/.test(words[z])) parts.push({ kind: "label", text: words[z], unknown: true })
  return parts
}

// Relative time for the header's SYNCED stat. `epochMs` is 0 before the
// first successful fetch ever lands.
function formatRelativeTime(epochMs) {
  if (!epochMs) return "never"
  var deltaSec = Math.max(0, Math.round((Date.now() - epochMs) / 1000))
  if (deltaSec < 45) return "just now"
  var deltaMin = Math.round(deltaSec / 60)
  if (deltaMin < 60) return deltaMin + "m ago"
  var deltaHour = Math.round(deltaMin / 60)
  if (deltaHour < 24) return deltaHour + "h ago"
  var deltaDay = Math.round(deltaHour / 24)
  return deltaDay + "d ago"
}

// curl exits non-zero with an empty stdout body on HTTP errors (-f), so the
// only signal available for a friendly message is the exit code and
// whatever curl printed to stderr.
function errorMessageForExit(exitCode, stderrText) {
  var text = String(stderrText || "")
  if (text.indexOf("401") !== -1 || text.indexOf("403") !== -1)
    return "Todoist rejected the API token — check it in Settings."
  if (text.indexOf("Could not resolve host") !== -1 || text.indexOf("Couldn't connect") !== -1
    || text.indexOf("Failed to connect") !== -1 || text.indexOf("Network is unreachable") !== -1)
    return "Couldn't reach Todoist — check your connection."
  if (exitCode === 28) return "Todoist took too long to respond."
  var firstLine = text.split("\n")[0]
  return "Something went wrong talking to Todoist" + (firstLine !== "" ? (": " + firstLine) : ".")
}
