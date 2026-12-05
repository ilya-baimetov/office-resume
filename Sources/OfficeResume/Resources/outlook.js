// Invoked by osascript. Only open windows are inspected.
ObjC.import("Foundation");
function readCheckpoint(path) {
    const text = $.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, null);
    if (!text) throw new Error("Cannot read Outlook checkpoint");
    return JSON.parse(ObjC.unwrap(text));
}

function describe(w) {
    const kind = w.class();
    const bounds = w.bounds();
    if (kind === "mainWindow") return {kind, bounds, view: w.view()};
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

function inspect(app) {
    return app.windows().map(w => {
        try { return describe(w); }
        catch (_) { return {kind: "unresolved"}; }
    });
}

function resume(app, state) {
    if (state.version !== 1 || !Array.isArray(state.windows)) throw new Error("Unknown Outlook checkpoint");
    let restored = 0;
    let skipped = 0;
    for (const entry of state.windows) {
        try {
            if (entry.kind === "unresolved") { skipped++; continue; }
            let live = app.windows();
            if (entry.kind === "mainWindow") {
                const matches = live.filter(w => w.class() === "mainWindow" && w.view() === entry.view);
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
                if (matches.length !== 1) { skipped++; continue; }
                matches[0].bounds = entry.bounds;
            }
            restored++;
        } catch (_) { skipped++; }
    }
    return {restored, skipped};
}

function run(args) {
    const app = Application("com.microsoft.Outlook");
    if (args[0] === "capture") {
        if (!app.running()) throw new Error("Outlook is closed");
        return JSON.stringify({version: 1, windows: inspect(app)});
    }
    if (args[0] === "restore") return JSON.stringify(resume(app, readCheckpoint(args[1])));
    throw new Error("Unknown operation");
}
