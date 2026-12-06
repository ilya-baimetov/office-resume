// Native acceptance helper. Targets the status item by its accessibility description.
function run(args) {
    const se = Application("System Events");
    const menuProcess = se.processes.byName("OfficeResume");
    const owner = se.processes.byName("MenuBarAgent");
    function visibleMenu() {
        try {
            const menu = menuProcess.menuBars[0].menuBarItems[0].menus[0];
            if (menu.size().every(n => n > 0) && menu.menuItems.byName("Resume Office").exists()) return menu;
        } catch (_) {}
    }
    function openMenu() {
        const visible = visibleMenu();
        if (visible) return visible;
        let button;
        if (owner.exists()) {
            for (const win of owner.windows()) {
                for (const group of win.groups()) {
                    button = group.buttons().find(b => b.description() === "Office Resume");
                    if (button) break;
                }
                if (button) break;
            }
        }
        if (button) button.click(); else menuProcess.menuBars[0].menuBarItems[0].click();
        for (let attempt = 0; attempt < 30; attempt++) {
            delay(0.1);
            const menu = visibleMenu();
            if (menu) return menu;
        }
        throw Error("The Office Resume status menu did not appear");
    }
    const menu = openMenu();
    if (args.length === 0) {
        const entries = menu.menuItems().map(row => [row.name(), row.enabled()]);
        se.keyCode(53);
        return JSON.stringify(entries);
    }
    const allowed = ["Quit Office", "Resume Office"];
    if (args.length !== 1 || !allowed.includes(args[0])) throw Error("Unknown menu action");
    const row = menu.menuItems.byName(args[0]);
    if (!row.exists() || !row.enabled()) {
        se.keyCode(53);
        throw Error("The requested Office Resume menu action is unavailable");
    }
    row.click();
}
