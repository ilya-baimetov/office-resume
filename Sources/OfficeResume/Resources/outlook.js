// Invoked by osascript. Only open windows are inspected.
ObjC.import("Foundation");
function readCheckpoint(path) {
    const text = $.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, null);
    if (!text) throw new Error("Cannot read Outlook checkpoint");
    return JSON.parse(ObjC.unwrap(text));
}

function describe(w, saveDraft, app, automatic) {
    const kind = w.class();
    const bounds = w.bounds();
    if (kind === "mainWindow") return {kind, bounds, view: w.view(), title: w.name()};
    const item = w.object();
    const type = item.class();
    if (!["incomingMessage", "outgoingMessage", "message"].includes(type)) {
        throw new Error("Window has no scriptable mail item");
    }
    const accountID = item.account().id();
    const id = item.id();
    if (!Number.isInteger(id) || !Number.isInteger(accountID)) throw new Error("Missing mail identity");
    const draft = kind === "draftWindow" || (type === "outgoingMessage" && item.wasSent() === false);
    const result = {kind: draft ? "draft" : "message", id, accountID, bounds};
    if (draft) {
        if (saveDraft) app.save(w);
        if (item.wasSent() !== false || item.folder().id() !== item.account().drafts().id()) {
            if (automatic) throw new Error("The draft item is not available in its account's Drafts yet");
            return {kind: "unprotected", reason: "The original unsent item was not found in its account's Drafts"};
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

function inspect(app, saveDraft, automatic) {
    const entries = [];
    for (const w of app.windows()) {
        const windowClass = readProperty(() => w.class());
        const bounds = readProperty(() => w.bounds());
        const minimized = readProperty(() => w.miniaturized());
        if (windowClass === "window" && bounds && bounds.width === 0 && bounds.height === 0 &&
            minimized === false && readProperty(() => w.visible()) === false &&
            readProperty(() => w.object()) === null) continue;
        try { entries.push(describe(w, saveDraft, app, automatic)); }
        catch (_) {
            entries.push({kind: "unresolved", windowClass, bounds, minimized,
                title: readProperty(() => w.name()), reason: "Outlook did not expose a usable item identity"});
        }
    }
    return entries;
}

function resume(app, state, mode) {
    if (state.version !== 1 || !Array.isArray(state.windows)) throw new Error("Unknown Outlook checkpoint");
    let restored = 0;
    let skipped = 0;
    for (const entry of state.windows) {
        try {
            if (entry.kind === "draftText" && (mode === "automatic-restore" ||
                (mode === "planned-restore" && entry.verifiedInDrafts === true))) continue;
            if (entry.kind === "unresolved") { skipped++; continue; }
            let live = app.windows();
            if (entry.kind === "mainWindow") {
                const matchingViews = () => app.windows().filter(w => w.class() === "mainWindow" && w.view() === entry.view);
                let matches = matchingViews();
                if (mode !== "restore" && !matches.length && state.windows.filter(w =>
                    w.kind === "mainWindow" && w.view === entry.view).length === 1) {
                    app.mainWindows.push(app.MainWindow({view: entry.view}));
                    for (let attempt = 0; attempt < 20 && !matches.length; attempt++) {
                        delay(0.2); matches = matchingViews();
                    }
                }
                if (matches.length !== 1 || state.windows.filter(w =>
                    w.kind === "mainWindow" && w.view === entry.view).length !== 1) { skipped++; continue; }
                matches[0].bounds = entry.bounds;
            } else {
                if (!["draft", "message"].includes(entry.kind)) { skipped++; continue; }
                const item = app.messages.byId(entry.id);
                if (!item.exists() || item.account().id() !== entry.accountID) { skipped++; continue; }
                if (entry.kind === "draft" && (item.folder().id() !== item.account().drafts().id() ||
                    item.wasSent() !== false)) { skipped++; continue; }
                const matching = () => app.windows().filter(w => {
                    try {
                        const o = w.object();
                        return o.id() === entry.id && o.account().id() === entry.accountID;
                    } catch (_) { return false; }
                });
                let matches = matching();
                if (matches.length === 0) {
                    app.open(item);
                    for (let attempt = 0; attempt < 20 && !matches.length; attempt++) {
                        delay(0.2); matches = matching();
                    }
                }
                if (matches.length !== 1 || (entry.kind === "draft" && matches[0].class() !== "draftWindow")) {
                    skipped++; continue;
                }
                matches[0].bounds = entry.bounds;
            }
            restored++;
        } catch (_) { skipped++; }
    }
    return {restored, skipped};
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
