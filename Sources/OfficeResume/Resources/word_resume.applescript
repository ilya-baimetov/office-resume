on documentAt(filePath)
    set expected to (POSIX file filePath) as alias
    set wantedName to name of (info for expected)
    set matchedDocument to missing value
    tell application "Microsoft Word"
        repeat with i from 1 to (count documents)
            set d to document i
            if name of d is wantedName and path of d is not "" then
                set actual to (full name of d) as alias
                if actual = expected then
                    if matchedDocument is not missing value then error "Ambiguous Word document path"
                    set matchedDocument to d
                end if
            end if
        end repeat
        if matchedDocument is not missing value then
            if (count of windows of matchedDocument) is not 1 then error "Multiple Word windows for one document"
        end if
    end tell
    return matchedDocument
end documentAt

on run argv
    set operation to item 1 of argv
    with timeout of 30 seconds
        if operation is "apply" then
            tell application "Microsoft Word" to run VB macro macro name "OfficeResumeRestore.OfficeResumeApplyBody"
            return "ok"
        end if
        if operation is "has-untitled" then
            set wanted to item 2 of argv
            tell application "Microsoft Word"
                repeat with i from 1 to (count documents)
                    set trackedDoc to document i
                    if name of trackedDoc is wanted and path of trackedDoc is "" then return "yes"
                end repeat
            end tell
            return "no"
        end if
        set d to my documentAt(item 2 of argv)
        if d is missing value then return "closed"
        tell application "Microsoft Word"
            if operation is "inspect" then
                if read only of d then return "read-only"
                if saved of d then return "clean"
                return "dirty"
            else if operation is "close-source" then
                if not saved of d then error "Recovery source has live edits"
                close d saving ask
                return "closed"
            else if operation is "place" then
                set w to window 1 of d
                set x to (item 3 of argv) as integer
                set y to (item 4 of argv) as integer
                set wide to (item 5 of argv) as integer
                set tall to (item 6 of argv) as integer
                set mode to (item 7 of argv) as integer
                if window state of w is not window state normal then set window state of w to window state normal
                set width of w to wide
                set height of w to tall
                set left position of w to x
                set top of w to y
                if mode = 1 then set window state of w to window state maximize
                if mode = 2 then set window state of w to window state minimize
                if mode = 0 then
                    if (left position of w is not x) or (top of w is not y) or (width of w is not wide) or (height of w is not tall) then error "Word could not restore the captured frame"
                else if mode = 1 and window state of w is not window state maximize then
                    error "Word could not maximize this window"
                else if mode = 2 and window state of w is not window state minimize then
                    error "Word could not minimize this window"
                end if
                return "ok"
            end if
        end tell
    end timeout
    error "Unknown Word restore operation"
end run
