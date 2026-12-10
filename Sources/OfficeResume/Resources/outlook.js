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

function resumeMessage(app, entry, attempt) {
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
    let matches = matching();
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
    if (matches.length !== 1 || (entry.kind === "draft" && matches[0].class() !== "draftWindow")) return false;
    matches[0].bounds = entry.bounds;
    return true;
}

function frameKey(bounds) {
    if (!bounds || bounds.width <= 0 || bounds.height <= 0) return undefined;
    const frame = [bounds.x, bounds.y, bounds.width, bounds.height];
    return frame.every(Number.isFinite) ? JSON.stringify(frame) : undefined;
}

function readMainWindow(window, view = readProperty(() => window.view())) {
    if (!view) return {window, view};
    const title = readProperty(() => window.name());
    const bounds = readProperty(() => window.bounds());
    return {window, view, title, bounds, frame: frameKey(bounds)};
}

function matchMainWindows(saved, live) {
    const matches = new Map();
    const used = new Set();
    function remaining(entry) {
        return live.filter(row => row.view === entry.view && !used.has(row));
    }
    function bind(entry, row) {
        matches.set(entry, row);
        used.add(row);
    }
    // Reserve exact matches before considering any window whose frame or title changed.
    for (const entry of saved) {
        const row = remaining(entry).find(row => entry.title && row.title === entry.title && row.frame === entry.frame);
        if (row) bind(entry, row);
    }
    for (const entry of saved) {
        if (matches.has(entry) || !entry.title) continue;
        const rows = remaining(entry).filter(row => row.title === entry.title);
        const requests = saved.filter(other => !matches.has(other) && other.view === entry.view && other.title === entry.title);
        if (rows.length === 1 && requests.every(other =>
            JSON.stringify(other.folderPath) === JSON.stringify(entry.folderPath))) bind(entry, rows[0]);
    }
    for (const entry of saved) {
        if (matches.has(entry)) continue;
        const rows = remaining(entry);
        const requests = saved.filter(other => other.view === entry.view && !matches.has(other));
        if (rows.length === 1 && requests.length === 1) bind(entry, rows[0]);
    }
    return matches;
}

// Read IDs only when a saved window actually needs creating. Native window
// order can change after a new window opens, so the typed ID distinguishes it.
function mainWindowIdentities(app) {
    const rows = app.mainWindows().map(window => ({window, id: window.id(), view: window.view()}));
    if (rows.some(row => !Number.isInteger(row.id) || typeof row.view !== "string" || !row.view) ||
        new Set(rows.map(row => row.id)).size !== rows.length) throw new Error("Unreadable Outlook window identity");
    return rows;
}

function restoreMainWindows(app, entries, mode) {
    const saved = entries.flatMap((entry, index) => {
        const frame = frameKey(entry.bounds);
        return entry.kind === "mainWindow" && typeof entry.view === "string" && entry.view && frame
            ? [{...entry, frame, index}] : [];
    });
    const folders = [];
    const total = entries.filter(entry => entry.kind === "mainWindow").length;
    if (!saved.length) return {restored: 0, skipped: total, folders};
    let live;
    try { live = retryOutlookRead(() => app.mainWindows().map(window => readMainWindow(window))); }
    catch (_) { return {restored: 0, skipped: total, folders}; }
    const assigned = matchMainWindows(saved, live);
    let restored = 0;
    function place(entry, row) {
        if (row.frame !== entry.frame) row.window.bounds = entry.bounds;
        restored++;
        if (Array.isArray(entry.folderPath) && entry.folderPath.length && row.title) {
            folders.push({index: entry.index, title: row.title, bounds: entry.bounds});
        }
    }
    // Finish using original native references before creating anything that might reorder them.
    for (const [entry, row] of assigned) {
        try { retryOutlookRead(() => place(entry, row)); } catch (_) {}
    }
    if (mode !== "restore" && live.every(row => row.view)) {
        let identities;
        for (const entry of saved) {
            if (assigned.has(entry)) continue;
            const wanted = saved.filter(row => row.view === entry.view).length;
            if (live.filter(row => row.view === entry.view).length >= wanted) continue;
            let requested = false, baseline, opened;
            try {
                retryOutlookRead(() => {
                    if (!baseline) baseline = identities || mainWindowIdentities(app);
                    if (baseline.filter(row => row.view === entry.view).length >= wanted) return;
                    if (!requested) {
                        requested = true;
                        app.mainWindows.push(app.MainWindow({view: entry.view}));
                    }
                    if (!opened) {
                        const old = new Set(baseline.map(row => row.id));
                        const readNew = () => {
                            identities = mainWindowIdentities(app);
                            return identities.filter(row => row.view === entry.view && !old.has(row.id));
                        };
                        let added = readNew();
                        if (!added.length) { delay(4); added = readNew(); } // One final read, no polling.
                        if (added.length === 1) opened = readMainWindow(added[0].window, added[0].view);
                    }
                    if (opened) place(entry, opened);
                });
            } catch (_) {
                // The open may have been accepted. Recheck the inventory for the next entry.
                identities = undefined;
            }
        }
    }
    return {restored, skipped: total - restored, folders};
}

function resume(app, state, mode) {
    if (state.version !== 1 || !Array.isArray(state.windows)) throw new Error("Unknown Outlook checkpoint");
    const result = restoreMainWindows(app, state.windows, mode);
    for (const entry of state.windows) {
        if (entry.kind === "mainWindow") continue;
        // Swift reports the terminal result for every native AX compose entry.
        if (entry.kind === "draftText" && (mode === "automatic-restore" || mode === "planned-restore")) continue;
        const attempt = {requested: false};
        try {
            if (retryOutlookRead(() => resumeMessage(app, entry, attempt))) result.restored++;
            else result.skipped++;
        } catch (_) { result.skipped++; }
    }
    return result;
}

function run(args) {
    const app = Application("com.microsoft.Outlook");
    if (["capture", "prepare", "automatic-capture"].includes(args[0])) {
        if (!app.running()) throw new Error("Outlook is closed");
        return JSON.stringify({version: 1, windows: inspect(app, args[0] === "prepare", args[0] === "automatic-capture")});
    }
    if (["restore", "planned-restore", "automatic-restore"].includes(args[0]))
        return JSON.stringify(resume(app, readCheckpoint(args[1]), args[0]));
    throw new Error("Unknown operation");
}
