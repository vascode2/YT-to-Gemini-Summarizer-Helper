param(
    [Parameter(Mandatory = $true)]
    [int]$WindowHandle,
    [Parameter(Mandatory = $true)]
    [string]$PayloadPath,
    [Parameter(Mandatory = $true)]
    [string]$StatusPath,
    [switch]$StartNewChat,
    [switch]$PrepareOnly
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$ae = [System.Windows.Automation.AutomationElement]
$ct = [System.Windows.Automation.ControlType]
$scope = [System.Windows.Automation.TreeScope]::Descendants
$editCondition = [System.Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty, $ct::Edit)
$valuePattern = [System.Windows.Automation.ValuePattern]::Pattern
$invokePattern = [System.Windows.Automation.InvokePattern]::Pattern
$timeoutMs = 8000

function New-EnabledControlCondition([System.Windows.Automation.ControlType]$Type, [string]$Name) {
    return [System.Windows.Automation.AndCondition]::new([System.Windows.Automation.Condition[]]@(
        [System.Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty, $Type)
        [System.Windows.Automation.PropertyCondition]::new($ae::NameProperty, $Name)
        [System.Windows.Automation.PropertyCondition]::new($ae::IsEnabledProperty, $true)
    ))
}

function Get-Composer($Root) {
    foreach ($element in $Root.FindAll($scope, $editCondition)) {
        $info = $element.Current
        if ($info.Name -ne 'Ask Gemini' -and $info.Name -ne 'Enter a prompt for Gemini' -and -not ([string]$info.ClassName).Contains('ql-editor')) { continue }
        $pattern = $null
        if ($element.TryGetCurrentPattern($valuePattern, [ref]$pattern)) {
            return @{ Element = $element; Pattern = $pattern }
        }
    }
}

function Wait-ForUiState([scriptblock]$Probe, [string]$TimeoutMessage) {
    # Stopwatch is monotonic and available in Windows PowerShell 5.1 (TickCount64 is not).
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $timeoutMs) {
        try {
            $result = & $Probe
            if ($result) { return $result }
        }
        catch [System.Windows.Automation.ElementNotAvailableException] {
            # Gemini can replace its accessibility elements while rendering. Query afresh.
        }
        # React to a warm composer faster without polling a cold app this often.
        $pollMs = if ($timer.ElapsedMilliseconds -lt 250) { 30 } else { 100 }
        Start-Sleep -Milliseconds $pollMs
    }
    throw $TimeoutMessage
}

function Test-ComposerEmpty([string]$value) {
    $normalized = $value.Trim()
    return [string]::IsNullOrEmpty($normalized) -or $normalized -eq 'Ask Gemini'
}

try {
    $root = $ae::FromHandle([IntPtr]$WindowHandle)
    if (-not $root -or $root.Current.Name -ne 'Gemini') { throw 'Gemini desktop window handle is invalid.' }

    $payload = [IO.File]::ReadAllText($PayloadPath, [Text.Encoding]::UTF8).Trim()
    if ([string]::IsNullOrWhiteSpace($payload)) { throw 'Gemini desktop payload is empty.' }

    if ($StartNewChat) {
        $newChatCondition = New-EnabledControlCondition $ct::Hyperlink 'New chat'
        $newChat = Wait-ForUiState { $root.FindFirst($scope, $newChatCondition) } 'Gemini desktop New chat control did not become ready.'
        $newChat.GetCurrentPattern($invokePattern).Invoke()
        Start-Sleep -Milliseconds 400 # Let the new chat replace the previous composer.
    }

    # An active Electron window can still be loading its accessibility tree.
    $null = Wait-ForUiState {
        $state = Get-Composer $root
        if ($state -and $state.Element.Current.IsEnabled -and -not $state.Pattern.Current.IsReadOnly) {
            $state.Element.SetFocus()
            $state.Pattern.SetValue($payload)
            $true
        }
    } 'Gemini desktop composer did not become ready.'

    # Text can be readable before Gemini exposes/enables Send. Only submit while
    # the composer still contains exactly our prompt, and never retry the Send itself.
    $sendCondition = New-EnabledControlCondition $ct::Button 'Send message'
    $readyToSend = Wait-ForUiState {
        $state = Get-Composer $root
        if ($state -and ([string]$state.Pattern.Current.Value).Trim() -ceq $payload) {
            $button = $root.FindFirst($scope, $sendCondition)
            $send = $null
            if ($button -and $button.TryGetCurrentPattern($invokePattern, [ref]$send)) {
                @{ Composer = $state; Send = $send }
            }
        }
    } 'Gemini desktop did not show an enabled Send message button with the complete prompt.'

    if ($PrepareOnly) {
        $readyToSend.Composer.Pattern.SetValue('')
        [IO.File]::WriteAllText($StatusPath, 'prepared', [Text.Encoding]::ASCII)
        exit 0
    }

    $readyToSend.Send.Invoke()
    $null = Wait-ForUiState {
        $state = Get-Composer $root
        $state -and (Test-ComposerEmpty ([string]$state.Pattern.Current.Value))
    } 'Gemini desktop did not clear the composer after Send.'

    [IO.File]::WriteAllText($StatusPath, 'sent', [Text.Encoding]::ASCII)
    exit 0
}
catch {
    [IO.File]::WriteAllText($StatusPath, ('error: ' + $_.Exception.Message), [Text.UTF8Encoding]::new($false))
    exit 1
}
