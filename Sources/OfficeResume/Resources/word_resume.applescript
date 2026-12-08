use framework "Foundation"
use scripting additions

on canonicalPath(p)
    set s to current application's NSString's stringWithString:p
    if p starts with "/" then set s to s's stringByResolvingSymlinksInPath()
    return s's precomposedStringWithCanonicalMapping()
end canonicalPath

on resolvedDocPath(parentPath, nativeName)
    if parentPath is "" or nativeName contains "://" then return ""
    if nativeName starts with "/" then return nativeName
    try
        return POSIX path of (nativeName as alias)
    on error
        if parentPath starts with "/" then return parentPath & "/" & nativeName
        return ""
    end try
end resolvedDocPath

on documentAt(filePath)
    set expectedPath to my canonicalPath(filePath)
    set wantedName to ((current application's NSString's stringWithString:filePath)'s lastPathComponent()) as text
    set matchedDocument to missing value
    tell application "Microsoft Word"
        repeat with i from 1 to (count documents)
            set d to document i
            if name of d is wantedName and path of d is not "" then
                set resolved to my resolvedDocPath(path of d as text, full name of d as text)
                if resolved is not "" and ((my canonicalPath(resolved))'s isEqualToString:expectedPath) as boolean then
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
        if operation is "untitled-caption" then
            tell application "Microsoft Word"
                set d to document (item 2 of argv)
                if path of d is not "" or (count of windows of d) is not 1 then error "Cannot identify the matching untitled window"
                return caption of window 1 of d
            end tell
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
                -- Resolve source properties before creation changes Word's document indices.
                set expectedTemplate to full name of attached template of d as text
                if expectedTemplate is "" or expectedTemplate is (full name of d as text) then error "Unresolved source template"
                set expectedBody to current application's NSString's stringWithString:(content of text object of d as text)
                set dest to create new document attached template (item 2 of argv)
                if path of dest is not "" or (count of windows of dest) is not 1 then error "Word did not create an untitled document"
                set restoredTemplate to full name of attached template of dest as text
                if not (((my canonicalPath(expectedTemplate))'s isEqualToString:(my canonicalPath(restoredTemplate))) as boolean) then error "Restored template differs from the source"
                if not ((expectedBody's isEqualToString:(content of text object of dest as text)) as boolean) then error "Restored document text differs"
                set saved of dest to false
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
                return "ok"
            end if
        end tell
    end timeout
    error "Unknown Word restore operation"
end run
