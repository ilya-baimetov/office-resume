use AppleScript version "2.4"
use framework "Foundation"
use framework "AppKit"
use scripting additions

on userHome()
    return (current application's NSHomeDirectoryForUser(current application's NSUserName())) as text
end userHome

on rootDir()
    return my userHome() & "/Library/Application Support/Office Resume/Word/"
end rootDir

on readUTF8(p)
    set {s, err} to current application's NSString's stringWithContentsOfFile:p encoding:4 |error|:(reference)
    if s is missing value then error "Cannot read command file"
    return s as text
end readUTF8

on writeUTF8(s, p)
    set {ok, err} to (current application's NSString's stringWithString:s)'s writeToFile:p atomically:true encoding:4 |error|:(reference)
    if not ok then error "Cannot write command payload"
end writeUTF8

on storeCall(op, token, body)
    set tmp to missing value
    try
        set base to my rootDir()
        set helper to my userHome() & "/Library/Application Scripts/com.microsoft.Word/OfficeResume/word_store.py"
        set tmp to base & "message-" & ((current application's NSUUID's UUID()'s UUIDString()) as text)
        my writeUTF8(body, tmp)
        set resultText to do shell script "OFFICE_RESUME_WORD_ROOT=" & quoted form of base & " PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 " & quoted form of helper & " " & quoted form of op & " " & quoted form of token & " " & quoted form of tmp
        current application's NSFileManager's defaultManager()'s removeItemAtPath:tmp |error|:(missing value)
        return resultText
    on error msg
        if tmp is not missing value then current application's NSFileManager's defaultManager()'s removeItemAtPath:tmp |error|:(missing value)
        return "ERROR " & msg
    end try
end storeCall

on splitCall(op, s)
    set n to offset of linefeed in s
    if n < 2 then return "ERROR Invalid request"
    return my storeCall(op, text 1 thru (n - 1) of s, text (n + 1) thru -1 of s)
end splitCall

on request(ignored)
    try
        set token to my readUTF8(my rootDir() & "caller")
        set mode to my storeCall("begin", token, "")
        if mode is not "quit" and mode is not "probe" then return "ERROR No active capture command: " & mode
        return token & linefeed & mode & linefeed & my readUTF8(my rootDir() & "windows")
    on error msg
        return "ERROR " & msg
    end try
end request

on posixPath(p)
    try
        if p contains "://" then return "ERROR Remote original"
        if p does not start with "/" then set p to POSIX path of (p as alias)
        set resolved to ((current application's NSString's stringWithString:p)'s stringByResolvingSymlinksInPath()) as text
        set f to current application's NSURL's fileURLWithPath:resolved
        set {attrs, err} to f's resourceValuesForKeys:{current application's NSURLVolumeIsLocalKey, current application's NSURLIsUbiquitousItemKey, current application's NSURLIsRegularFileKey} |error|:(reference)
        if attrs is missing value then return "ERROR Cannot verify original location"
        if not ((attrs's objectForKey:(current application's NSURLVolumeIsLocalKey)) as boolean) then return "ERROR Non-local document"
        if not ((attrs's objectForKey:(current application's NSURLIsRegularFileKey)) as boolean) then return "ERROR Not a regular document"
        set ubiquitous to attrs's objectForKey:(current application's NSURLIsUbiquitousItemKey)
        if ubiquitous is not missing value and (ubiquitous as boolean) then return "ERROR Cloud-managed original"
        set home to my userHome()
        if resolved starts with (home & "/Library/CloudStorage/") or resolved starts with (home & "/Library/Mobile Documents/") then return "ERROR Cloud-managed original"
        return resolved
    on error msg
        return "ERROR " & msg
    end try
end posixPath

on stage(s)
    return my splitCall("stage", s)
end stage

on commit(s)
    -- The command process checked this before capture. Check again here while
    -- Word is still blocked on the result, before publishing the quit intent.
    set token to text 1 thru ((offset of linefeed in s) - 1) of s
    set mode to my storeCall("begin", token, "")
    if mode is "quit" then
        repeat with bundleID in {"com.microsoft.Excel", "com.microsoft.Powerpoint", "com.microsoft.Outlook"}
            if (count of (current application's NSRunningApplication's runningApplicationsWithBundleIdentifier:(contents of bundleID))) > 0 then return "ERROR Unsupported Office app is running: " & bundleID
        end repeat
    else if mode is not "probe" then
        return "ERROR Capture command expired"
    end if
    return my splitCall("commit", s)
end commit

on recordFailure(s)
    return my splitCall("fail", s)
end recordFailure

on restoreRequest(ignored)
    try
        set token to my readUTF8(my rootDir() & "restore-token")
        if my storeCall("restore-authorized", token, "") is not "OK" then return "ERROR No active resume command"
        return my readUTF8(my rootDir() & "restore-request.txt")
    on error msg
        return "ERROR " & msg
    end try
end restoreRequest

on restoreResult(s)
    set token to my readUTF8(my rootDir() & "restore-token")
    if my storeCall("restore-authorized", token, "") is not "OK" then return "ERROR No active resume command"
    set n to offset of linefeed in s
    if n is not 37 then return "ERROR Invalid restore response"
    set attempt to text 1 thru 36 of s
    set parsed to current application's NSUUID's alloc()'s initWithUUIDString:attempt
    if parsed is missing value then return "ERROR Invalid restore response ID"
    set requestRows to paragraphs of (my readUTF8(my rootDir() & "restore-request.txt"))
    if (count of requestRows) is not 3 then return "ERROR Invalid restore request"
    if (item 3 of requestRows) is not attempt then return "ERROR Stale restore response"
    my writeUTF8(text (n + 1) thru -1 of s, my rootDir() & "restore-proof-" & attempt & ".txt")
    return "OK"
end restoreResult
