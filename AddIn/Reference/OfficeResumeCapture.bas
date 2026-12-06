Attribute VB_Name = "OfficeResumeCapture"
Option Explicit

Private Const bridge As String = "OfficeResumeWord.scpt"
Private busy As Boolean

Private Function callBridge(ByVal action As String, ByVal value As String) As String
    Dim result As String
    result = AppleScriptTask(bridge, action, value)
    If Left$(result, 6) = "ERROR " Then Err.Raise vbObjectError + 711, , Mid$(result, 7)
    callBridge = result
End Function

Private Sub require(ByVal ok As Boolean, ByVal message As String)
    If Not ok Then Err.Raise vbObjectError + 712, , message
End Sub

Private Function numberText(ByVal value As Single) As String
    numberText = Trim$(Str$(value))
End Function

Private Sub checkHost(ByVal count As Long)
    Dim loadedTemplate As Template
    require Documents.Count = count And Windows.Count = count, "Word's document or window inventory changed"
    For Each loadedTemplate In Templates
        require loadedTemplate.Saved, "unsaved template " & loadedTemplate.Name
    Next loadedTemplate
End Sub

' All document observations, publication and the final quit run on Word's main
' thread, in one synchronous macro. Never pump its event queue with DoEvents.
Public Sub OfficeResumeCaptureSession()
    If busy Then Exit Sub
    busy = True
    Dim request As String, mode As String, context As String, response As String
    Dim count As Long, i As Long, doc As Document, win As Window
    Dim docs() As Document, names() As String, paths() As String, xml() As String
    Dim data As String, fields() As String, current As String, totalBytes As Double
    Dim saved() As Boolean
    On Error GoTo failed
    response = callBridge("request", "")
    fields = Split(response, vbLf)
    require UBound(fields) = 2, "missing capture request"
    request = fields(0)
    mode = fields(1)
    require mode = "quit" Or mode = "probe", "unknown operation"
    count = Documents.Count
    require count > 0, "no Word documents"
    require count = CLng(fields(2)), "Accessibility and Word disagree on the window count"
    checkHost count
    ReDim docs(1 To count), names(1 To count), paths(1 To count), xml(1 To count), saved(1 To count)
    For i = 1 To count
        Set doc = Documents(i)
        Set docs(i) = doc
        names(i) = doc.Name
        context = doc.Name
        require InStr(context, vbLf) = 0 And InStr(context, vbCr) = 0, "unsupported document name"
        require doc.Windows.Count = 1, "multiple windows for document"
        require doc.Type = wdTypeDocument, "unsupported document type"
        require Not doc.ReadOnly And Not doc.HasPassword And doc.ProtectionType = wdNoProtection, "protected document"
        If Len(doc.Path) > 0 Then
            require LCase$(Right$(doc.Name, 5)) = ".docx", "only local DOCX originals are supported"
            require Not doc.AutoSaveOn, "AutoSave is enabled for the original"
            paths(i) = callBridge("posixPath", doc.FullName)
            require Left$(paths(i), 1) = "/" And InStr(paths(i), vbLf) = 0 And InStr(paths(i), vbCr) = 0, "unsupported original path"
        End If
        Set win = doc.Windows(1)
        saved(i) = doc.Saved
        data = Join(Array(CStr(i), context, paths(i), numberText(win.Left), numberText(win.Top), _
                    numberText(win.Width), numberText(win.Height), CStr(win.WindowState), IIf(saved(i), "1", "0")), vbLf)
        xml(i) = doc.WordOpenXML
        totalBytes = totalBytes + LenB(xml(i))
        require totalBytes <= 134217728#, "capture exceeds the 128 MiB session limit"
        require Len(xml(i)) > 0, "empty document export"
        require callBridge("stage", request & vbLf & data & vbLf & xml(i)) = "OK", "staging failed"
    Next i
    For i = 1 To count
        context = names(i)
        Set doc = Documents(i)
        require doc Is docs(i), "document identity changed"
        require doc.Name = names(i) And doc.Windows.Count = 1 And doc.Saved = saved(i), "document identity or windows changed"
        If Len(doc.Path) > 0 Then
            current = callBridge("posixPath", doc.FullName)
        Else
            current = ""
        End If
        require current = paths(i), "original association changed"
        require StrComp(xml(i), doc.WordOpenXML, vbBinaryCompare) = 0, "content changed during capture"
    Next i
    context = "Word"
    checkHost count
    require callBridge("commit", request & vbLf & CStr(count)) = "OK", "publication failed"
    If mode = "quit" Then
        ' Mac Word can ignore Application.Quit while servicing a macro Apple event.
        ' Close only the verified document objects, before returning to the event loop.
        For i = count To 1 Step -1
            context = names(i)
            require Documents.Count = i, "document inventory changed during quit"
            require StrComp(xml(i), docs(i).WordOpenXML, vbBinaryCompare) = 0, "document changed during quit"
            docs(i).Close SaveChanges:=wdDoNotSaveChanges
        Next i
        require Documents.Count = 0, "Word still has open documents"
        response = callBridge("closedDocuments", request)
        require response = "OK", "document closure was not acknowledged"
        Application.Quit SaveChanges:=wdDoNotSaveChanges
    End If
    busy = False
    Exit Sub
failed:
    response = context & ": " & Err.Description
    On Error Resume Next
    If request <> "" Then response = callBridge("recordFailure", request & vbLf & response)
    busy = False
End Sub
