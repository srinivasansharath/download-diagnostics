# Presentation only. ASCII source remains readable by Windows PowerShell 5.1.
$script:terminalColor=$false
$script:terminalEmoji=$false
function Initialize-TerminalStyle([switch]$Plain) {
    $script:terminalColor=$false;$script:terminalEmoji=$false
    if($Plain -or $env:DOWNLOAD_DIAGNOSTICS_PLAIN -eq '1' -or [Console]::IsOutputRedirected -or $env:TERM -eq 'dumb'){return}
    $knownTerminal=([string]$env:TERM_PROGRAM -in @('iTerm.app','Apple_Terminal','WezTerm','vscode','ghostty')) -or [bool]$env:WT_SESSION -or [bool]$env:KITTY_WINDOW_ID
    $colorCapable=($env:OS -eq 'Windows_NT') -or $knownTerminal -or [bool]$env:COLORTERM -or ([string]$env:TERM -match '^(xterm|screen|tmux|rxvt|vt100|linux|ansi)')
    $noColor=[Environment]::GetEnvironmentVariables('Process').Contains('NO_COLOR')
    $script:terminalColor=$colorCapable -and -not $noColor
    $utf8=$false
    try{$utf8=[Console]::OutputEncoding.CodePage -eq 65001}catch{}
    $script:terminalEmoji=$knownTerminal -and $utf8
}
function Write-TerminalText([string]$Text,[string]$Kind='normal',[switch]$NoNewline) {
    # Write-Host can emit SGR reset codes even without an explicit color.
    if(-not $script:terminalColor){
        if($NoNewline){[Console]::Write($Text)}else{[Console]::WriteLine($Text)}
        return
    }
    $arguments=@{Object=$Text;NoNewline=[bool]$NoNewline}
    if($script:terminalColor){
        $color=switch($Kind){'accent'{'Cyan'} 'muted'{'DarkGray'} 'success'{'Green'} 'warning'{'Yellow'} 'error'{'Red'} default{$null}}
        if($null -ne $color){$arguments.ForegroundColor=$color}
    }
    Write-Host @arguments
}
function Get-TerminalOutcomeStyle([string]$Outcome) {
    if($Outcome -in @('completed','diagnostics_passed')){return 'success'}
    if($Outcome -in @('interrupted','diagnostics_inconclusive')){return 'warning'}
    return 'error'
}
function Write-TerminalTitle([string]$Text) {
    if($script:terminalEmoji){$Text=[char]::ConvertFromUtf32(0x1F50E)+' '+$Text}
    Write-TerminalText $Text 'accent'
}
function Write-TerminalSummary([string]$Text,[string]$Outcome,[bool]$Synthetic=$false) {
    $outcomeStyle=if($Synthetic){'warning'}else{Get-TerminalOutcomeStyle $Outcome}
    foreach($line in ($Text -split '\r?\n')){
        $kind='normal';$value=$line
        if($line -in @('DOWNLOAD RESULTS','DOWNLOAD FAILED','CONNECTIVITY CHECK')){
            $kind=$outcomeStyle
            if($script:terminalEmoji){
                $point=if($outcomeStyle -eq 'success'){0x2705}elseif($outcomeStyle -eq 'warning'){0x26A0}else{0x274C}
                $value=[char]::ConvertFromUtf32($point)+' '+$line
            }
        } elseif($line -match '^  (TRANSFER|CONNECTION|REQUESTS|TEST DETAILS)$'){$kind='accent'}
        elseif($line -match '^  Result(?:\s|:)'){$kind=$outcomeStyle}
        elseif($line -match '^  Next step:'){$kind='warning'}
        elseif($line -match '^-+$|^MB decimal|^Probe times|^The test was interrupted|^  Owner:'){$kind='muted'}
        Write-TerminalText $value $kind
    }
}
