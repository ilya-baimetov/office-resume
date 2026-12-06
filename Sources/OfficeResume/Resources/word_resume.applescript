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

on applyBody(dst, src)
    tell application "Microsoft Word"
        if read only of dst or protection type of dst is not no document protection or track revisions of dst then error "Destination cannot accept recovered edits"
        set fromRange to create range src start 0 end ((end of content of text object of src) - 1)
        set toRange to create range dst start 0 end ((end of content of text object of dst) - 1)
        if not saved of src or not saved of dst then error "Source or destination has live edits"
        set formatted text of toRange to formatted text of fromRange
        set srcMark to font object of last character of text object of src
        set dstMark to font object of last character of text object of dst
        if bold of dstMark is not bold of srcMark then set bold of dstMark to bold of srcMark
        if italic of dstMark is not italic of srcMark then set italic of dstMark to italic of srcMark
        if bold bi of dstMark is not bold bi of srcMark then set bold bi of dstMark to bold bi of srcMark
        if italic bi of dstMark is not italic bi of srcMark then set italic bi of dstMark to italic bi of srcMark
        if content of text object of dst is not content of text object of src then error "Word restored a different body"
    end tell
end applyBody

on exportLiveCopy(dst, originalPath, outputPath)
    tell application "Microsoft Word"
        set copyDoc to create new document attached template originalPath
        if path of copyDoc is not "" then error "Word did not create an independent copy"
        try
            if content of text object of copyDoc is not content of text object of dst then error "Word copy differs from live text"
            save as copyDoc file name outputPath file format format document add to recent files false
        on error msg number errnum
            try
                if path of copyDoc is "" and saved of copyDoc then close copyDoc saving ask
            end try
            error msg number errnum
        end try
        -- Look up the exact output path again. Save As can invalidate the old object specifier.
        set proofDoc to my documentAt(outputPath)
        if proofDoc is missing value then error "Word did not produce the verification copy"
        if not saved of proofDoc then error "Verification copy has live edits"
        close proofDoc saving ask
    end tell
end exportLiveCopy

on run argv
    set operation to item 1 of argv
    with timeout of 30 seconds
        if operation is "apply" or operation is "verify" then
            set originalPath to item 2 of argv
            set dst to my documentAt(originalPath)
            if dst is missing value then error "Original is no longer open"
            if operation is "apply" then
                set src to my documentAt(item 3 of argv)
                if src is missing value or item 3 of argv is originalPath then error "Invalid transfer source"
                my applyBody(dst, src)
            end if
            my exportLiveCopy(dst, originalPath, item 4 of argv)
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
        if operation is "place-untitled" then
            tell application "Microsoft Word"
                set d to document (item 2 of argv)
                if path of d is not "" or (count of windows of d) is not 1 then error "Untitled document changed before placement"
            end tell
        else
            set d to my documentAt(item 2 of argv)
        end if
        if d is missing value then return "closed"
        tell application "Microsoft Word"
            if operation is "new-from-capture" then
                if not saved of d then error "Capture source has live edits"
                set originalTemplate to full name of attached template of d
                if originalTemplate is "" or originalTemplate is full name of d then error "Unresolved source template"
                set dest to create new document attached template (item 2 of argv)
                set saved of dest to false
                if path of dest is not "" or (count of windows of dest) is not 1 then error "Word did not create an untitled document"
                if full name of attached template of dest is not originalTemplate then error "Restored template differs from the source"
                if content of text object of dest is not content of text object of d then error "Restored document text differs"
                return (name of dest) & linefeed & (caption of window 1 of dest)
            else if operation is "inspect" then
                if read only of d then return "read-only"
                if saved of d then return "clean"
                return "dirty"
            else if operation is "close-source" then
                if not saved of d then error "Recovery source has live edits"
                close d saving ask
                return "closed"
            else if operation is "place" or operation is "place-untitled" then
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
