Option Explicit

Dim shell, files, folder, executable, script, result
Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
folder = files.GetParentFolderName(WScript.ScriptFullName)
executable = shell.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
script = files.BuildPath(folder, "panel.ps1")
shell.CurrentDirectory = folder
result = shell.Run(Chr(34) & executable & Chr(34) & _
    " -NoProfile -STA -ExecutionPolicy Bypass -File " & Chr(34) & script & Chr(34), 0, True)
If result <> 0 Then
    MsgBox "Hermes TIIT could not start. Run Hermes-TIIT.cmd --console to see the error.", vbExclamation, "Hermes TIIT"
End If
WScript.Quit result
