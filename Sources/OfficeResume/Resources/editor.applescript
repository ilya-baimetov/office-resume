use framework "Foundation"
use scripting additions

on localPath(f)
    tell application id "__APP__"
        set parentPath to path of f as text
        if parentPath is "" then return ""
        set nativeName to full name of f as text
    end tell
    return my resolvedPath(parentPath, nativeName)
end localPath

on resolvedPath(parentPath, nativeName)
    if parentPath is "" then return ""
    -- Office can expose a cloud URL, POSIX path, or classic HFS path.
    if nativeName starts with "/" or nativeName contains "://" then return nativeName
    try
        return POSIX path of (nativeName as alias)
    on error
        if parentPath starts with "/" then return parentPath & "/" & nativeName
        return nativeName
    end try
end resolvedPath

on sameText(a, b)
    return ((current application's NSString's stringWithString:a)'s isEqualToString:b) as boolean
end sameText

on localOriginalIsReadOnly(p)
    if p does not start with "/" then return false
    set fm to current application's NSFileManager's defaultManager()
    if not ((fm's fileExistsAtPath:p) as boolean) then return false
    return not ((fm's isWritableFileAtPath:p) as boolean)
end localOriginalIsReadOnly

-- Excel normally returns a matrix, but a one-cell range returns a scalar.
on fragmentMatrix(vals, widthInCells)
    if class of vals is not list then return {{vals}}
    if widthInCells > 1 and (count vals) > 0 and class of item 1 of vals is not list then return {vals}
    return vals
end fragmentMatrix

on fragmentCellValue(v)
    if class of v is boolean then return {cellFlag:v}
    if class of v is integer or class of v is real then return {cellNumber:v}
    if v is not missing value then
        try
            return {cellText:v as text}
        end try
    end if
    return {cellText:""}
end fragmentCellValue

on encodeRows(payload)
    set encoded to current application's NSJSONSerialization's dataWithJSONObject:payload options:0 |error|:(missing value)
    return (current application's NSString's alloc()'s initWithData:encoded encoding:4) as text
end encodeRows

on listDocuments(windowInventory)
    tell application id "__APP__"
        set officeNames to name of every __OBJECT__
        if (count officeNames) = 0 then return {}
        -- Reading the properties as columns avoids one round trip per property per document.
        try
            set parents to path of every __OBJECT__
            set filenames to full name of every __OBJECT__
            if not windowInventory then set flags to saved of every __OBJECT__
            set total to count officeNames
            if total is not (count parents) or total is not (count filenames) then error "Inventory changed"
            if not windowInventory then
                if total is not (count flags) then error "Inventory changed"
            end if
            if not (my sameText(my encodeRows(officeNames), my encodeRows(name of every __OBJECT__))) then error "Inventory changed"
            set rowsFound to {}
            repeat with i from 1 to total
                if windowInventory then
                    set end of rowsFound to {item i of officeNames as text, item i of parents as text, item i of filenames as text}
                else
                    set end of rowsFound to {item i of officeNames as text, my resolvedPath(item i of parents as text, item i of filenames as text), item i of flags as boolean}
                end if
            end repeat
            return rowsFound
        on error
            -- Some host versions do not return every property as a collection.
            set rowsFound to {}
            repeat with i from 1 to count __OBJECT__s
                set f to __OBJECT__ i
                if windowInventory then
                    set end of rowsFound to {name of f as text, path of f as text, full name of f as text}
                else
                    set end of rowsFound to {name of f as text, my localPath(f), saved of f as boolean}
                end if
            end repeat
            return rowsFound
        end try
    end tell
end listDocuments

-- Resolve the exact native name and path before changing a live document.
on matchingDocument(wantedName, wantedPath, officeNames)
    tell application id "__APP__"
        set matched to missing value
        repeat with i from 1 to count officeNames
            if my sameText(item i of officeNames as text, wantedName) then
                set f to __OBJECT__ i
                if my sameText(name of f as text, wantedName) and my sameText(my localPath(f), wantedPath) then
                    if matched is not missing value then error "Ambiguous document identity"
                    set matched to f
                end if
            end if
        end repeat
        if matched is missing value then error "Document changed before operation"
        return matched
    end tell
end matchingDocument

on saveNamedDocument(matched, wantedPath)
    tell application id "__APP__"
        if wantedPath is "" then error "Expected a named document"
        if not saved of matched then
            if (read only of matched) or my localOriginalIsReadOnly(wantedPath) then error "The original is read-only and has unsaved edits"
            save matched
            if not saved of matched then error "The native save did not finish"
        end if
    end tell
end saveNamedDocument

on saveNamedBatch(argv, officeNames)
    set receipts to {}
    repeat with i from 2 to count argv by 2
        set startedAt to current application's NSDate's timeIntervalSinceReferenceDate()
        try
            set wantedPath to item (i + 1) of argv
            set matched to my matchingDocument(item i of argv, wantedPath, officeNames)
            my saveNamedDocument(matched, wantedPath)
            set end of receipts to {true, "", false}
        on error reason
            set finishedAt to current application's NSDate's timeIntervalSinceReferenceDate()
            set end of receipts to {false, reason, ((finishedAt - startedAt) < 2)}
        end try
    end repeat
    return my encodeRows(receipts)
end saveNamedBatch

on performCommand(argv)
    set actionName to item 1 of argv
    if not (application id "__APP__" is running) then error "Editor exited"
    if actionName is "capture" then set destinationFile to POSIX file (item 4 of argv)
    with timeout of 20 seconds
        tell application id "__APP__"
            if actionName is "list" or actionName is "window-documents" then
                set payloadRows to my listDocuments(actionName is "window-documents")
            else if actionName is "untitled-captions" then
                set f to __OBJECT__ (item 2 of argv)
                if path of f as text is not "" then error "Expected an untitled source"
                set addAtText to item 3 of argv
                if addAtText is not "" then
                    __ADD_WINDOW__
                end if
                set collectedTitles to {}
                repeat with i from 1 to count __COLLECTION__ of f
                    set end of collectedTitles to caption of (__WINDOW_KIND__ i of f) as text
                end repeat
                set payloadRows to collectedTitles
            else if actionName is "marked-presentation" then
                set token to item 2 of argv
                set ownerName to item 3 of argv
                __MARKED__
            else if actionName is "queue-workbooks" then
                -- Keep the same open options. The caller confirms the whole batch in the live inventory.
                ignoring application responses
                    repeat with workbookIndex from 2 to count argv
                        set workbookTarget to item workbookIndex of argv
                        __OPEN_WORKBOOK__
                    end repeat
                end ignoring
                return "ok"
            else if actionName is "open-workbook" then
                set workbookTarget to item 2 of argv
                __OPEN_WORKBOOK__
                return "ok"
            else if actionName is "save-named-batch" then
                return my saveNamedBatch(argv, name of every __OBJECT__)
            else
                set wantedName to item 2 of argv
                set wantedPath to item 3 of argv
                set matched to my matchingDocument(wantedName, wantedPath, name of every __OBJECT__)
                if actionName is "save" or actionName is "close" then
                    my saveNamedDocument(matched, wantedPath)
                    if actionName is "close" then close matched saving yes
                else if actionName is "close-seed" then
                    if wantedPath is "" or not saved of matched then error "Transfer file has live edits"
                    close matched saving no
                else if actionName is "fragment" then
                    if wantedPath is not "" then error "Expected an untitled source"
                    __FRAGMENT__
                    return my encodeRows(payloadRows)
                else if actionName is "capture" then
                    if wantedPath is not "" then error "Expected an untitled document"
                    set outputPath to item 4 of argv
                    __CAPTURE__
                else
                    error "Unknown editor operation"
                end if
                return "ok"
            end if
        end tell
        return my encodeRows(payloadRows)
    end timeout
end performCommand

-- The Swift adapter sends one request at a time. EOF releases this host's runtime.
on readBytes(reader, byteCount)
    set buffer to current application's NSMutableData's alloc()'s init()
    repeat while (buffer's |length|() as integer) < byteCount
        set chunk to reader's readDataOfLength:(byteCount - (buffer's |length|() as integer))
        if (chunk's |length|() as integer) = 0 then return missing value
        buffer's appendData:chunk
    end repeat
    return buffer
end readBytes

on run argv
    if argv is not {"session"} then return my performCommand(argv)
    set reader to current application's NSFileHandle's fileHandleWithStandardInput()
    set writer to current application's NSFileHandle's fileHandleWithStandardOutput()
    repeat
        set header to my readBytes(reader, 8)
        if header is missing value then exit repeat
        set sizeText to current application's NSString's alloc()'s initWithData:header encoding:4
        set payload to my readBytes(reader, sizeText as integer)
        if payload is missing value then exit repeat
        try
            set args to (current application's NSJSONSerialization's JSONObjectWithData:payload options:0 |error|:(missing value)) as list
            set response to {true, my performCommand(args)}
        on error reason
            set response to {false, reason}
        end try
        set replyLine to current application's NSString's stringWithString:((my encodeRows(response)) & linefeed)
        writer's writeData:(replyLine's dataUsingEncoding:4)
    end repeat
end run
