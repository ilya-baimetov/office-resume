/* global Office */
"use strict";

function officeCall(invoke) {
    return new Promise((resolve, reject) => invoke(result => {
        if (result.status === Office.AsyncResultStatus.Succeeded) resolve(result.value);
        else reject(new Error(result.error.message));
    }));
}

async function exportDocument(doc) {
    const file = await officeCall(done => doc.getFileAsync(
        Office.FileType.Compressed, { sliceSize: 1024 * 1024 }, done));
    try {
        if (!file.size || file.size > 128 * 1024 * 1024) {
            throw new Error("The prototype supports documents up to 128 MiB.");
        }
        const parts = [];
        for (let i = 0; i < file.sliceCount; i++) {
            const slice = await officeCall(done => file.getSliceAsync(i, done));
            parts.push(Uint8Array.from(slice.data));
        }
        const blob = new Blob(parts);
        if (blob.size !== file.size) throw new Error("Office returned an incomplete document.");
        return blob;
    } finally {
        await officeCall(done => file.closeAsync(done));
    }
}

if (typeof module !== "undefined") module.exports = { exportDocument };
if (typeof Office !== "undefined" && typeof document !== "undefined") Office.onReady(() => {
    const button = document.getElementById("protect");
    const status = document.getElementById("status");
    const session = crypto.randomUUID();
    const token = new URLSearchParams(location.hash.slice(1)).get("token");
    if (!token || !Office.context.requirements.isSetSupported("CompressedFile")) {
        status.textContent = "Local pairing or whole-document export is unavailable in this window.";
        return;
    }
    button.disabled = false;
    status.textContent = "Ready";
    let enabled = false;
    let timer;
    async function tick() {
        button.disabled = true;
        try {
            const data = await exportDocument(Office.context.document);
            const response = await fetch("/checkpoint/" + session, {
                method: "POST", headers: { Authorization: "Bearer " + token }, body: data
            });
            if (!response.ok) throw new Error("Local storage returned HTTP " + response.status);
            const result = await response.json();
            status.textContent = "Saved " + new Date().toLocaleTimeString() + " · " + result.file;
        } catch (error) {
            status.textContent = "Checkpoint failed. " + error.message;
        } finally {
            button.disabled = false;
            if (enabled) timer = setTimeout(tick, 60000);
        }
    }
    button.onclick = () => {
        enabled = !enabled;
        button.textContent = enabled ? "Stop checkpoints" : "Start checkpoints";
        if (enabled) tick();
        else { clearTimeout(timer); status.textContent = "Paused"; }
    };
});
