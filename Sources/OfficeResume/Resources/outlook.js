// Invoked by osascript. Only open windows are inspected.
ObjC.import("Foundation");
function readCheckpoint(path) {
    const text = $.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, null);
    if (!text) throw new Error("Cannot read Outlook checkpoint");
    return JSON.parse(ObjC.unwrap(text));
}

function describe(w, saveDraft, app, automatic, attempt) {
    const kind = w.class();
    const bounds = w.bounds();
    if (kind === "mainWindow") return {kind, bounds, view: w.view(), title: w.name()};
    let item = w.object();
    const type = item.class();
    if (!["incomingMessage", "outgoingMessage", "message"].includes(type)) {
        throw new Error("Window has no scriptable mail item");
    }
    const draft = kind === "draftWindow" || (type === "outgoingMessage" && item.wasSent() === false);
    if (draft && saveDraft) {
        if (attempt.saveFailed) throw new Error("Outlook did not confirm saving the draft");
        if (!attempt.requested) {
            attempt.requested = true;
            try { app.save(w); } catch (error) {
                attempt.saveFailed = true;
                throw error;
            }
        }
        item = w.object();
    }
    const accountID = item.account().id();
    const id = item.id();
    if (!Number.isInteger(id) || !Number.isInteger(accountID)) throw new Error("Missing mail identity");
    const result = {kind: draft ? "draft" : "message", id, accountID, bounds};
    if (draft) {
        if (item.wasSent() !== false || item.folder().id() !== item.account().drafts().id()) {
            if (automatic) throw new Error("The draft item is not available in its account's Drafts yet");
            return {kind: "unprotected", bounds, title: readProperty(() => w.name()), reason: "The original unsent item was not found in its account's Drafts"};
        }
        result.subject = item.subject();
        result.body = item.content();
        const addresses = items => items().map(r => r.emailAddress().address);
        result.to = addresses(() => item.toRecipients());
        result.cc = addresses(() => item.ccRecipients());
        result.bcc = addresses(() => item.bccRecipients());
        result.attachments = item.attachments().map(a => a.name());
    }
    return result;
}

function readProperty(read) {
    try { return read(); } catch (_) { return undefined; }
}

// Retry a quick read failure once. The caller carries mutation state across
// attempts because Outlook can accept an open/save before reporting an error.
function retryOutlookRead(operation) {
    const start = Date.now();
    try { return operation(); } catch (error) {
        if (Date.now() - start >= 2000 || /timed out|permission|not authorized|cancell?ed|unavailable/i.test(String(error))) throw error;
        delay(0.25);
        return operation();
    }
}

function inspect(app, saveDraft, automatic) {
    const entries = [];
    for (const w of app.windows()) {
        const windowClass = readProperty(() => w.class());
        const bounds = readProperty(() => w.bounds());
        const minimized = readProperty(() => w.miniaturized());
        if (windowClass === "window" && bounds && bounds.width === 0 && bounds.height === 0 &&
            minimized === false && readProperty(() => w.visible()) === false &&
            readProperty(() => w.object()) === null) continue;
        const attempt = {requested: false};
        const inspectOne = () => describe(w, saveDraft, app, automatic, attempt);
        try { entries.push(saveDraft && windowClass === "draftWindow" ? retryOutlookRead(inspectOne) : inspectOne()); }
        catch (_) {
            entries.push({kind: attempt.requested ? "unprotected" : "unresolved", windowClass, bounds, minimized,
                title: readProperty(() => w.name()), reason: "Outlook did not expose a usable item identity"});
        }
    }
    return entries;
}

function resumeView(app, entry, mode, attempt) {
    let matches;
    if (entry.kind === "mainWindow") {
        const matching = () => app.windows().filter(w => w.class() === "mainWindow" && w.view() === entry.view);
        matches = matching();
        if (!matches.length && mode !== "restore") {
            if (!attempt.requested) {
                attempt.requested = true;
                app.mainWindows.push(app.MainWindow({view: entry.view}));
            }
            matches = matching();
            if (!matches.length) {
                delay(4);
                matches = matching();
            }
        }
    } else {
        if (!["draft", "message"].includes(entry.kind)) return false;
        const item = app.messages.byId(entry.id);
        if (!item.exists() || item.account().id() !== entry.accountID) return false;
        if (entry.kind === "draft" && (item.folder().id() !== item.account().drafts().id() || item.wasSent() !== false)) return false;
        const matching = () => app.windows().filter(w => {
            const type = w.class();
            if (type === "mainWindow") return false;
            // New Outlook also exposes generic, AX-only windows without an item.
            const object = type === "window" ? readProperty(() => w.object()) : w.object();
            return !!object && object.id() === entry.id && object.account().id() === entry.accountID;
        });
        matches = matching();
        if (!matches.length) {
            if (!attempt.requested) {
                attempt.requested = true;
                app.open(item);
            }
            matches = matching();
            if (!matches.length) {
                delay(4);
                matches = matching();
            }
        }
        if (matches.length === 1 && entry.kind === "draft" && matches[0].class() !== "draftWindow") return false;
    }
    if (matches.length !== 1) return false;
    matches[0].bounds = entry.bounds;
    return true;
}

// Query the typed main-window collection. A missing view invalidates the whole
// result: it could be a second mail window. Compose and message bodies are never read.
function mailFolderWindows(app) {
    const windows = app.mainWindows().map(window => ({window, view: window.view()}));
    if (windows.some(({view}) => typeof view !== "string" || !view))
        throw new Error("Unreadable Outlook main window");
    if (windows.filter(({view}) => view === "mail view").length !== 1) return [];
    return windows.map(({window, view}) => {
        const describe = () => ({kind: "mainWindow", view, title: window.name(), bounds: window.bounds()});
        // The non-mail keys are only used to reuse a complete snapshot.
        return view === "mail view" ? describe() : (readProperty(describe) || {kind: "mainWindow", view});
    });
}

function matchingMainViewSets(groups, app) {
    const repeated = new Map([...groups].filter(([, entries]) => entries.length > 1));
    if (!repeated.size) return new Set();
    function key(title, bounds) {
        if (typeof title !== "string" || !title || !bounds) return null;
        const frame = [bounds.x, bounds.y, bounds.width, bounds.height];
        return frame.every(Number.isFinite) ? JSON.stringify([title, ...frame]) : null;
    }
    // Outlook can reopen its own windows. Verify repeated views as a set
    // without assigning an arbitrary saved frame to the wrong native window.
    const liveKeys = new Map([...repeated.keys()].map(view => [view, []]));
    try {
        for (const window of app.mainWindows()) {
            const keys = liveKeys.get(window.view());
            if (keys) keys.push(key(window.name(), window.bounds()));
        }
    } catch (_) { return new Set(); }
    const confirmed = new Set();
    for (const [view, entries] of repeated) {
        const saved = entries.map(entry => key(entry.title, entry.bounds)).sort();
        const live = liveKeys.get(view).sort();
        if (saved.length === live.length && saved.every((id, i) => id !== null && id === live[i])) confirmed.add(view);
    }
    return confirmed;
}

function resume(app, state, mode) {
    if (state.version !== 1 || !Array.isArray(state.windows)) throw new Error("Unknown Outlook checkpoint");
    let restored = 0;
    let skipped = 0;
    const mainGroups = new Map();
    for (const entry of state.windows) {
        if (entry.kind !== "mainWindow") continue;
        if (!mainGroups.has(entry.view)) mainGroups.set(entry.view, []);
        mainGroups.get(entry.view).push(entry);
    }
    const confirmedSets = matchingMainViewSets(mainGroups, app);
    for (const entry of state.windows) {
        // Swift reports the terminal result for every native AX compose entry.
        if (entry.kind === "draftText" && (mode === "automatic-restore" || mode === "planned-restore")) continue;
        if (entry.kind === "mainWindow" && mainGroups.get(entry.view).length > 1) {
            if (confirmedSets.has(entry.view)) restored++;
            else skipped++;
            continue;
        }
        const attempt = {requested: false};
        try {
            if (retryOutlookRead(() => resumeView(app, entry, mode, attempt))) restored++;
            else skipped++;
        } catch (_) { skipped++; }
    }
    const needsFolders = state.windows.some(entry => Array.isArray(entry.folderPath) && entry.folderPath.length > 0);
    // Swift restores AX drafts after this script returns. Classify the mail windows
    // after those mutations, once, rather than taking a snapshot that will be stale.
    if (!needsFolders || state.windows.some(entry => entry.kind === "draftText")) return {restored, skipped};
    try {
        return {restored, skipped, mainWindows: mailFolderWindows(app)};
    } catch (_) {
        return {restored, skipped};
    }
}

function run(args) {
    const app = Application("com.microsoft.Outlook");
    if (args[0] === "folder-windows") {
        if (!app.running()) throw new Error("Outlook is closed");
        return JSON.stringify({mainWindows: mailFolderWindows(app)});
    }
    if (["capture", "prepare", "automatic-capture"].includes(args[0])) {
        if (!app.running()) throw new Error("Outlook is closed");
        return JSON.stringify({version: 1, windows: inspect(app, args[0] === "prepare", args[0] === "automatic-capture")});
    }
    if (["restore", "planned-restore", "automatic-restore"].includes(args[0]))
        return JSON.stringify(resume(app, readCheckpoint(args[1]), args[0]));
    throw new Error("Unknown operation");
}
