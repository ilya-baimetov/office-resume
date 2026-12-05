Attribute VB_Name = "OfficeResumeRestore"
Option Explicit

' Runs synchronously on Word's UI thread. Never save either document here.
Public Sub OfficeResumeApplyBody()
    Dim attempt As String, parts() As String, d As Document, dst As Document, src As Document
    Dim toRange As Range, fromRange As Range, reply As String, ignored As String
    On Error GoTo Failed
    parts = Split(AppleScriptTask("OfficeResumeWord.scpt", "restoreRequest", ""), vbLf)
    If UBound(parts) <> 2 Then Err.Raise 5, , "Invalid recovery request"
    attempt = parts(2)
    If Len(attempt) <> 36 Then Err.Raise 5, , "Invalid restore attempt"
    If parts(0) = parts(1) Then Err.Raise 5, , "Source and original match"
    For Each d In Application.Documents
        If Len(d.Path) > 0 Then
            If StrComp(d.Name, Mid$(parts(0), InStrRev(parts(0), "/") + 1), vbTextCompare) = 0 Then
                If AppleScriptTask("OfficeResumeWord.scpt", "posixPath", d.FullName) = parts(0) Then
                    If Not dst Is Nothing Then Err.Raise 5, , "Ambiguous original"
                    Set dst = d
                End If
            End If
            If StrComp(d.Name, Mid$(parts(1), InStrRev(parts(1), "/") + 1), vbTextCompare) = 0 Then
                If AppleScriptTask("OfficeResumeWord.scpt", "posixPath", d.FullName) = parts(1) Then
                    If Not src Is Nothing Then Err.Raise 5, , "Ambiguous recovery source"
                    Set src = d
                End If
            End If
        End If
    Next d
    If dst Is Nothing Then Err.Raise 5, , "Requested original is unavailable"
    If parts(1) = "verify" Then
        If dst.Windows.Count <> 1 Then Err.Raise 5, , "Ambiguous original window"
        reply = "VERIFY" & vbLf & dst.WordOpenXML
        GoTo Report
    End If
    If src Is Nothing Then Err.Raise 5, , "A requested document is unavailable"
    If dst.Windows.Count <> 1 Or src.Windows.Count <> 1 Then Err.Raise 5, , "Ambiguous document window"
    If dst.ReadOnly Or Not dst.Saved Or Not src.Saved Then Err.Raise 5, , "A document is read-only or has live edits"
    If dst.AutoSaveOn Then Err.Raise 5, , "Original has AutoSave enabled"
    If dst.ProtectionType <> wdNoProtection Or dst.TrackRevisions Then Err.Raise 5, , "Protected or revision-tracked original"
    Set toRange = dst.Range(0, dst.Content.End - 1)
    Set fromRange = src.Range(0, src.Content.End - 1)
    toRange.FormattedText = fromRange.FormattedText
    ' The terminal paragraph mark is outside both ranges to avoid adding a paragraph.
    ' Word stores its typing style separately from the last run.
    Dim dstMark As Font, srcMark As Font
    Set dstMark = dst.Characters.Last.Font
    Set srcMark = src.Characters.Last.Font
    If dstMark.Bold <> srcMark.Bold Then dstMark.Bold = srcMark.Bold
    If dstMark.Italic <> srcMark.Italic Then dstMark.Italic = srcMark.Italic
    If dstMark.BoldBi <> srcMark.BoldBi Then dstMark.BoldBi = srcMark.BoldBi
    If dstMark.ItalicBi <> srcMark.ItalicBi Then dstMark.ItalicBi = srcMark.ItalicBi
    If dst.Content.Text <> src.Content.Text Then Err.Raise 5, , "Restored text differs"
    ' The helper checks the WordprocessingML runs returned by the live destination.
    reply = "VERIFY" & vbLf & dst.WordOpenXML
    GoTo Report
Failed:
    reply = "Word restore failed (" & CStr(Err.Number) & "): " & Err.Description
Report:
    If Len(attempt) = 36 Then
        ignored = AppleScriptTask("OfficeResumeWord.scpt", "restoreResult", attempt & vbLf & reply)
    End If
End Sub
