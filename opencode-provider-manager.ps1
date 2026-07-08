#requires -version 5.1
<#
  OpenCode Provider Manager - small WinForms GUI to add/remove custom
  providers from opencode.jsonc without destroying its comments.

  Rather than round-tripping the whole file through ConvertFrom-Json /
  ConvertTo-Json (which would strip every "//" and block comment in the
  file), this does a targeted text splice: it locates the top-level
  "provider": { ... } object with a small JSONC-aware scanner (strings,
  //-comments, and /* */-comments are all skipped correctly so brace
  counting doesn't get confused by them), enumerates its direct child
  entries, and only inserts/removes whole provider blocks as raw text.
  Every write is validated (comments/trailing-commas stripped, then
  ConvertFrom-Json) before it touches disk, and the previous file is
  always backed up first.
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:DefaultConfigPath = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc'
$script:ConfigPath = $DefaultConfigPath

# ---------------------------------------------------------------------------
# JSONC-aware text scanner: enough to find matching brackets and enumerate
# an object's direct child members while skipping strings and comments.
# ---------------------------------------------------------------------------

function Skip-Whitespace {
    param([string]$Text, [int]$Index)
    $i = $Index
    while ($i -lt $Text.Length) {
        $c = $Text[$i]
        if ($c -eq ' ' -or $c -eq "`t" -or $c -eq "`r" -or $c -eq "`n") { $i++; continue }
        if ($c -eq '/' -and ($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq '/') {
            $i += 2
            while ($i -lt $Text.Length -and $Text[$i] -ne "`n") { $i++ }
            continue
        }
        if ($c -eq '/' -and ($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq '*') {
            $i += 2
            while ($i -lt $Text.Length -and -not ($Text[$i] -eq '*' -and ($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq '/')) { $i++ }
            $i += 2
            continue
        }
        break
    }
    return $i
}

function Skip-JsonString {
    # $Index must point at the opening quote. Returns index just past the closing quote.
    param([string]$Text, [int]$Index)
    $i = $Index + 1
    while ($i -lt $Text.Length) {
        if ($Text[$i] -eq '\') { $i += 2; continue }
        if ($Text[$i] -eq '"') { $i++; break }
        $i++
    }
    return $i
}

function Find-MatchingBracket {
    # $Index must point at an opening '{' or '['. Returns index of its match.
    param([string]$Text, [int]$Index)
    $depth = 0
    $i = $Index
    while ($i -lt $Text.Length) {
        $c = $Text[$i]
        if ($c -eq '"') { $i = Skip-JsonString $Text $i; continue }
        if ($c -eq '/' -and ($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq '/') {
            $i += 2
            while ($i -lt $Text.Length -and $Text[$i] -ne "`n") { $i++ }
            continue
        }
        if ($c -eq '/' -and ($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq '*') {
            $i += 2
            while ($i -lt $Text.Length -and -not ($Text[$i] -eq '*' -and ($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq '/')) { $i++ }
            $i += 2
            continue
        }
        if ($c -eq '{' -or $c -eq '[') { $depth++; $i++; continue }
        if ($c -eq '}' -or $c -eq ']') {
            $depth--
            if ($depth -eq 0) { return $i }
            $i++
            continue
        }
        $i++
    }
    return -1
}

function Get-TopLevelMembers {
    # $BraceStart/$BraceEnd point at the '{' / matching '}' of the object.
    # Returns an ordered list of members with enough offsets to splice text
    # in/out (EntryStart..EntryEnd spans "key": value plus its trailing comma).
    param([string]$Text, [int]$BraceStart, [int]$BraceEnd)
    $members = New-Object System.Collections.Generic.List[object]
    $i = $BraceStart + 1
    while ($true) {
        $i = Skip-Whitespace $Text $i
        if ($i -ge $BraceEnd) { break }
        if ($Text[$i] -eq '}') { break }

        $entryStart = $i
        if ($Text[$i] -ne '"') { throw "Malformed config: expected a key string at offset $i." }
        $keyStrEnd = Skip-JsonString $Text $i
        $key = $Text.Substring($i + 1, $keyStrEnd - $i - 2)

        $i = Skip-Whitespace $Text $keyStrEnd
        if ($Text[$i] -ne ':') { throw "Malformed config: expected ':' after key '$key'." }
        $i++
        $i = Skip-Whitespace $Text $i

        $valueStart = $i
        $c = $Text[$i]
        if ($c -eq '{' -or $c -eq '[') {
            $valueEnd = (Find-MatchingBracket $Text $i) + 1
        } elseif ($c -eq '"') {
            $valueEnd = Skip-JsonString $Text $i
        } else {
            $j = $i
            while ($j -lt $BraceEnd -and $Text[$j] -notmatch '[,}\]]') { $j++ }
            $valueEnd = $j
        }

        $afterValue = Skip-Whitespace $Text $valueEnd
        $hasComma = $false
        $entryEnd = $valueEnd
        if ($afterValue -lt $BraceEnd -and $Text[$afterValue] -eq ',') {
            $hasComma = $true
            $entryEnd = $afterValue + 1
        }

        $isObject = ($c -eq '{')
        $members.Add([PSCustomObject]@{
            Key             = $key
            EntryStart      = $entryStart
            ValueStart      = $valueStart
            ValueEnd        = $valueEnd
            EntryEnd        = $entryEnd
            HasTrailingComma = $hasComma
            IsObject        = $isObject
            ObjectStart     = $(if ($isObject) { $valueStart } else { -1 })
            ObjectEnd       = $(if ($isObject) { $valueEnd - 1 } else { -1 })
        })

        $i = $entryEnd
    }
    return $members
}

function Get-ProviderBlockInfo {
    param([string]$Text)
    $m = [regex]::Match($Text, '"provider"\s*:\s*')
    if (-not $m.Success) { throw "Could not find a top-level ""provider"" key in the config file." }
    $i = Skip-Whitespace $Text ($m.Index + $m.Length)
    if ($i -ge $Text.Length -or $Text[$i] -ne '{') { throw "Expected '{' right after the ""provider"" key." }
    $braceStart = $i
    $braceEnd = Find-MatchingBracket $Text $braceStart
    if ($braceEnd -lt 0) { throw "Could not find the matching closing brace for the ""provider"" object." }
    $members = Get-TopLevelMembers $Text $braceStart $braceEnd
    return [PSCustomObject]@{ BraceStart = $braceStart; BraceEnd = $braceEnd; Members = $members }
}

function Remove-JsoncComments {
    # String-aware comment stripper: a naive regex would also mangle "//"
    # inside base URLs like "https://...". Walks the text once, copying
    # string literals verbatim (via Skip-JsonString) and only dropping
    # actual // and /* */ comments outside of strings.
    param([string]$Text)
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $Text.Length) {
        $c = $Text[$i]
        if ($c -eq '"') {
            $end = Skip-JsonString $Text $i
            $null = $sb.Append($Text.Substring($i, $end - $i))
            $i = $end
            continue
        }
        if ($c -eq '/' -and ($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq '/') {
            $i += 2
            while ($i -lt $Text.Length -and $Text[$i] -ne "`n") { $i++ }
            continue
        }
        if ($c -eq '/' -and ($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq '*') {
            $i += 2
            while ($i -lt $Text.Length -and -not ($Text[$i] -eq '*' -and ($i + 1) -lt $Text.Length -and $Text[$i + 1] -eq '/')) { $i++ }
            $i += 2
            continue
        }
        $null = $sb.Append($c)
        $i++
    }
    return $sb.ToString()
}

function Test-JsoncParses {
    # Cheap safety net: strip comments/trailing commas and confirm the
    # result still parses as JSON, before we ever write to disk.
    param([string]$Text)
    try {
        $stripped = Remove-JsoncComments -Text $Text
        $stripped = [regex]::Replace($stripped, ',(\s*[}\]])', '$1')
        $null = $stripped | ConvertFrom-Json -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

function Get-NewlineStyle {
    param([string]$Text)
    if ($Text.Contains("`r`n")) { return "`r`n" }
    return "`n"
}

function ConvertTo-JsonStringLiteral {
    param([string]$Value)
    if ($null -eq $Value) { $Value = '' }
    return $Value.Replace('\', '\\').Replace('"', '\"')
}

function Get-MemberRawValueText {
    param([string]$Text, [object]$Member)
    return $Text.Substring($Member.ValueStart, $Member.ValueEnd - $Member.ValueStart)
}

function Get-MemberStringValue {
    # Returns the unescaped string value of a member whose value is a JSON string literal.
    param([string]$Text, [object]$Member)
    $raw = Get-MemberRawValueText -Text $Text -Member $Member
    if ($raw.Length -ge 2 -and $raw[0] -eq '"' -and $raw[$raw.Length - 1] -eq '"') {
        $inner = $raw.Substring(1, $raw.Length - 2)
        return $inner.Replace('\"', '"').Replace('\\', '\')
    }
    return $raw
}

# ---------------------------------------------------------------------------
# Building / splicing provider entries
# ---------------------------------------------------------------------------

function New-ProviderEntryText {
    param(
        [string]$Key,
        [string]$DisplayName,
        [string]$Npm,
        [string]$BaseUrl,
        [string]$ApiKey,
        [array]$Models,   # array of @{ Id = ...; Name = ... }
        [string]$Newline
    )
    $k = ConvertTo-JsonStringLiteral $Key
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('    "' + $k + '": {')
    $lines.Add('      "name": "' + (ConvertTo-JsonStringLiteral $DisplayName) + '",')
    $lines.Add('      "npm": "' + (ConvertTo-JsonStringLiteral $Npm) + '",')
    $lines.Add('      "options": {')
    $lines.Add('        "baseURL": "' + (ConvertTo-JsonStringLiteral $BaseUrl) + '",')
    $lines.Add('        "apiKey": "' + (ConvertTo-JsonStringLiteral $ApiKey) + '"')
    if ($Models -and $Models.Count -gt 0) {
        $lines.Add('      },')
        $lines.Add('      "models": {')
        foreach ($m in $Models) {
            $lines.Add('        "' + (ConvertTo-JsonStringLiteral $m.Id) + '": {')
            $lines.Add('          "name": "' + (ConvertTo-JsonStringLiteral $m.Name) + '",')
            $lines.Add('          "tool_call": true,')
            $lines.Add('          "reasoning": false')
            $lines.Add('        },')
        }
        $lines.Add('      },')
    } else {
        $lines.Add('      },')
    }
    $lines.Add('    },')
    return ($lines -join $Newline)
}

function New-ModelItemEntryText {
    # A single "id": { ... }, entry at the indent depth used inside an
    # existing "models" object (8 spaces), for splicing one new model into
    # an already-existing models list.
    param([string]$Id, [string]$Name, [string]$Newline)
    $lines = @(
        '        "' + (ConvertTo-JsonStringLiteral $Id) + '": {',
        '          "name": "' + (ConvertTo-JsonStringLiteral $Name) + '",',
        '          "tool_call": true,',
        '          "reasoning": false',
        '        },'
    )
    return ($lines -join $Newline)
}

function New-EmptyModelsBlockEntryText {
    # Bootstrap entry for providers that don't have a "models" key yet.
    param([string]$Newline)
    return ('      "models": {' + $Newline + '      },')
}

function Add-ProviderEntry {
    param([string]$Text, [object]$ProviderBlock, [string]$EntryText, [string]$Newline)
    $members = $ProviderBlock.Members
    if ($members.Count -eq 0) {
        $insertAt = $ProviderBlock.BraceStart + 1
        $insertText = $Newline + $EntryText + $Newline + '  '
    } else {
        $last = $members[$members.Count - 1]
        $insertAt = $last.EntryEnd
        $insertText = $Newline + $EntryText
    }
    return $Text.Substring(0, $insertAt) + $insertText + $Text.Substring($insertAt)
}

function Remove-ProviderEntry {
    param([string]$Text, [object]$Member)
    $start = $Member.EntryStart
    # Trim back over this entry's own leading indentation, and the newline
    # that starts its line, so we delete the whole line rather than leaving
    # an orphaned blank/whitespace-only line. Deliberately do NOT also eat
    # the newline that follows EntryEnd: exactly one separator newline must
    # survive between whatever comes before and whatever comes after, and
    # the one already present right after EntryEnd (originally the
    # separator between this entry and the next thing in the object) is
    # that survivor. Eating it too would collapse two lines into one.
    while ($start -gt 0 -and ($Text[$start - 1] -eq ' ' -or $Text[$start - 1] -eq "`t")) { $start-- }
    if ($start -gt 0 -and $Text[$start - 1] -eq "`n") {
        $start--
        if ($start -gt 0 -and $Text[$start - 1] -eq "`r") { $start-- }
    }
    return $Text.Substring(0, $start) + $Text.Substring($Member.EntryEnd)
}

function Backup-ConfigFile {
    param([string]$Path)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupPath = "$Path.bak.$stamp"
    Copy-Item -LiteralPath $Path -Destination $backupPath -Force
    return $backupPath
}

function Save-ConfigText {
    param([string]$Path, [string]$Text)
    if (-not (Test-JsoncParses $Text)) {
        throw "Refusing to write: the resulting file would not parse as valid JSON(C). No changes were saved."
    }
    $backupPath = Backup-ConfigFile -Path $Path
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $utf8NoBom)
    return $backupPath
}

# ---------------------------------------------------------------------------
# Live model discovery (OpenAI-compatible GET {baseURL}/models)
# ---------------------------------------------------------------------------

function Get-ProviderLiveModels {
    param([string]$BaseUrl, [string]$ApiKey, [int]$TimeoutSec = 15)
    if ([string]::IsNullOrWhiteSpace($BaseUrl)) { throw "No base URL to query." }
    $url = $BaseUrl.TrimEnd('/') + '/models'
    $headers = @{}
    if (-not [string]::IsNullOrWhiteSpace($ApiKey)) { $headers['Authorization'] = "Bearer $ApiKey" }
    $resp = Invoke-RestMethod -Uri $url -Headers $headers -Method Get -TimeoutSec $TimeoutSec -ErrorAction Stop
    $ids = New-Object System.Collections.Generic.List[string]
    if ($resp -and $resp.data) {
        foreach ($m in $resp.data) {
            if ($m.id) { $ids.Add([string]$m.id) }
        }
    }
    return ($ids | Sort-Object -Unique)
}

function Show-ModelPickerDialog {
    param([string[]]$ModelIds, [string]$Title = 'Select Models')

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Title
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MinimizeBox = $false
    $dlg.MaximizeBox = $false
    $dlg.ClientSize = New-Object System.Drawing.Size(420, 460)

    $lblFilter = New-Object System.Windows.Forms.Label
    $lblFilter.Text = 'Filter:'
    $lblFilter.Location = New-Object System.Drawing.Point(12, 14)
    $lblFilter.Size = New-Object System.Drawing.Size(40, 20)
    $dlg.Controls.Add($lblFilter)

    $txtFilter = New-Object System.Windows.Forms.TextBox
    $txtFilter.Location = New-Object System.Drawing.Point(56, 11)
    $txtFilter.Size = New-Object System.Drawing.Size(352, 20)
    $dlg.Controls.Add($txtFilter)

    $clb = New-Object System.Windows.Forms.CheckedListBox
    $clb.Location = New-Object System.Drawing.Point(12, 38)
    $clb.Size = New-Object System.Drawing.Size(396, 330)
    $clb.CheckOnClick = $true
    $dlg.Controls.Add($clb)

    $lblCount = New-Object System.Windows.Forms.Label
    $lblCount.Location = New-Object System.Drawing.Point(12, 372)
    $lblCount.Size = New-Object System.Drawing.Size(396, 18)
    $lblCount.ForeColor = [System.Drawing.Color]::DimGray
    $lblCount.Text = "$($ModelIds.Count) model(s) found"
    $dlg.Controls.Add($lblCount)

    $checkedSet = New-Object 'System.Collections.Generic.HashSet[string]'
    $allIds = @($ModelIds)

    function Rebuild-PickerList {
        param([string]$FilterText)
        $clb.Items.Clear()
        foreach ($id in $allIds) {
            if ($FilterText -and ($id.IndexOf($FilterText, [System.StringComparison]::OrdinalIgnoreCase) -lt 0)) { continue }
            $idx = $clb.Items.Add($id)
            if ($checkedSet.Contains($id)) { $clb.SetItemChecked($idx, $true) }
        }
    }

    $clb.Add_ItemCheck({
        param($s, $e)
        $id = [string]$clb.Items[$e.Index]
        if ($e.NewValue -eq [System.Windows.Forms.CheckState]::Checked) {
            $null = $checkedSet.Add($id)
        } else {
            $null = $checkedSet.Remove($id)
        }
    })

    $txtFilter.Add_TextChanged({ Rebuild-PickerList -FilterText $txtFilter.Text })

    $btnAll = New-Object System.Windows.Forms.Button
    $btnAll.Text = 'Select All'
    $btnAll.Location = New-Object System.Drawing.Point(12, 396)
    $btnAll.Size = New-Object System.Drawing.Size(95, 26)
    $dlg.Controls.Add($btnAll)

    $btnNone = New-Object System.Windows.Forms.Button
    $btnNone.Text = 'Select None'
    $btnNone.Location = New-Object System.Drawing.Point(112, 396)
    $btnNone.Size = New-Object System.Drawing.Size(95, 26)
    $dlg.Controls.Add($btnNone)

    $btnAll.Add_Click({
        foreach ($id in $allIds) {
            if ($txtFilter.Text -and ($id.IndexOf($txtFilter.Text, [System.StringComparison]::OrdinalIgnoreCase) -lt 0)) { continue }
            $null = $checkedSet.Add($id)
        }
        Rebuild-PickerList -FilterText $txtFilter.Text
    })

    $btnNone.Add_Click({
        foreach ($id in $allIds) {
            if ($txtFilter.Text -and ($id.IndexOf($txtFilter.Text, [System.StringComparison]::OrdinalIgnoreCase) -lt 0)) { continue }
            $null = $checkedSet.Remove($id)
        }
        Rebuild-PickerList -FilterText $txtFilter.Text
    })

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'Add Selected'
    $btnOk.Location = New-Object System.Drawing.Point(242, 426)
    $btnOk.Size = New-Object System.Drawing.Size(95, 26)
    $dlg.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(313, 426)
    $btnCancel.Size = New-Object System.Drawing.Size(95, 26)
    $dlg.Controls.Add($btnCancel)

    $btnOk.Add_Click({
        if ($checkedSet.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show($dlg, 'Select at least one model, or Cancel.', 'Nothing selected', 'OK', 'Warning') | Out-Null
            return
        }
        $dlg.Tag = 'ok'
        $dlg.Close()
    })
    $btnCancel.Add_Click({
        $dlg.Tag = 'cancel'
        $dlg.Close()
    })

    Rebuild-PickerList -FilterText ''
    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel
    $dlg.ShowDialog() | Out-Null

    if ($dlg.Tag -eq 'ok') { return @($checkedSet) }
    return $null
}

# ---------------------------------------------------------------------------
# GUI
# ---------------------------------------------------------------------------

function Show-AddProviderDialog {
    param([string[]]$ExistingKeys)

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Add Provider'
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MinimizeBox = $false
    $dlg.MaximizeBox = $false
    $dlg.ClientSize = New-Object System.Drawing.Size(460, 430)

    $y = 12
    $labelW = 110
    $fieldX = 130
    $fieldW = 310

    function New-Label($text, $yPos) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $text
        $l.Location = New-Object System.Drawing.Point(12, $yPos)
        $l.Size = New-Object System.Drawing.Size($labelW, 20)
        $dlg.Controls.Add($l)
    }

    New-Label 'Provider key:' $y
    $txtKey = New-Object System.Windows.Forms.TextBox
    $txtKey.Location = New-Object System.Drawing.Point($fieldX, $y)
    $txtKey.Size = New-Object System.Drawing.Size($fieldW, 20)
    $dlg.Controls.Add($txtKey)
    $y += 28

    New-Label 'Display name:' $y
    $txtName = New-Object System.Windows.Forms.TextBox
    $txtName.Location = New-Object System.Drawing.Point($fieldX, $y)
    $txtName.Size = New-Object System.Drawing.Size($fieldW, 20)
    $dlg.Controls.Add($txtName)
    $y += 28

    New-Label 'npm package:' $y
    $txtNpm = New-Object System.Windows.Forms.TextBox
    $txtNpm.Location = New-Object System.Drawing.Point($fieldX, $y)
    $txtNpm.Size = New-Object System.Drawing.Size($fieldW, 20)
    $txtNpm.Text = '@ai-sdk/openai-compatible'
    $dlg.Controls.Add($txtNpm)
    $y += 28

    New-Label 'Base URL:' $y
    $txtBaseUrl = New-Object System.Windows.Forms.TextBox
    $txtBaseUrl.Location = New-Object System.Drawing.Point($fieldX, $y)
    $txtBaseUrl.Size = New-Object System.Drawing.Size($fieldW, 20)
    $dlg.Controls.Add($txtBaseUrl)
    $y += 28

    New-Label 'API key (optional):' $y
    $txtApiKey = New-Object System.Windows.Forms.TextBox
    $txtApiKey.Location = New-Object System.Drawing.Point($fieldX, $y)
    $txtApiKey.Size = New-Object System.Drawing.Size($fieldW, 20)
    $txtApiKey.UseSystemPasswordChar = $true
    $dlg.Controls.Add($txtApiKey)
    $y += 28

    New-Label 'Models (optional):' $y
    $btnFetch = New-Object System.Windows.Forms.Button
    $btnFetch.Text = 'Fetch Models from Provider...'
    $btnFetch.Location = New-Object System.Drawing.Point(230, ($y - 2))
    $btnFetch.Size = New-Object System.Drawing.Size(210, 24)
    $dlg.Controls.Add($btnFetch)
    $y += 20
    $hint = New-Object System.Windows.Forms.Label
    $hint.Text = 'One per line: model-id  or  model-id | Display Name'
    $hint.Location = New-Object System.Drawing.Point(12, $y)
    $hint.Size = New-Object System.Drawing.Size(430, 16)
    $hint.ForeColor = [System.Drawing.Color]::DimGray
    $dlg.Controls.Add($hint)
    $y += 18

    $txtModels = New-Object System.Windows.Forms.TextBox
    $txtModels.Location = New-Object System.Drawing.Point(12, $y)
    $txtModels.Size = New-Object System.Drawing.Size(428, 100)
    $txtModels.Multiline = $true
    $txtModels.ScrollBars = 'Vertical'
    $txtModels.AcceptsReturn = $true
    $dlg.Controls.Add($txtModels)
    $y += 110

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'Add'
    $btnOk.Location = New-Object System.Drawing.Point(282, $y)
    $btnOk.Size = New-Object System.Drawing.Size(75, 26)
    $dlg.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(365, $y)
    $btnCancel.Size = New-Object System.Drawing.Size(75, 26)
    $dlg.Controls.Add($btnCancel)

    $result = $null

    $btnFetch.Add_Click({
        $baseUrl = $txtBaseUrl.Text.Trim()
        if ($baseUrl -eq '') {
            [System.Windows.Forms.MessageBox]::Show($dlg, 'Enter a Base URL first.', 'Missing field', 'OK', 'Warning') | Out-Null
            return
        }
        $existingIds = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($line in ($txtModels.Text -split "`r?`n")) {
            $t = $line.Trim()
            if ($t -eq '') { continue }
            $id = ($t -split '\|', 2)[0].Trim()
            if ($id -ne '') { $null = $existingIds.Add($id) }
        }

        $dlg.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        try {
            $fetched = Get-ProviderLiveModels -BaseUrl $baseUrl -ApiKey $txtApiKey.Text
        } catch {
            [System.Windows.Forms.MessageBox]::Show($dlg, "Failed to fetch models:`n$($_.Exception.Message)", 'Error', 'OK', 'Error') | Out-Null
            return
        } finally {
            $dlg.Cursor = [System.Windows.Forms.Cursors]::Default
        }

        $candidates = @($fetched | Where-Object { -not $existingIds.Contains($_) })
        if ($candidates.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show($dlg, "Fetched $($fetched.Count) model(s); all are already listed.", 'No new models', 'OK', 'Information') | Out-Null
            return
        }

        $chosen = Show-ModelPickerDialog -ModelIds $candidates -Title 'Select Models to Add'
        if (-not $chosen -or $chosen.Count -eq 0) { return }

        $existingText = $txtModels.Text.TrimEnd("`r", "`n")
        $newLines = ($chosen | Sort-Object) -join "`r`n"
        $txtModels.Text = if ($existingText -eq '') { $newLines } else { $existingText + "`r`n" + $newLines }
    })

    $btnOk.Add_Click({
        $key = $txtKey.Text.Trim()
        $baseUrl = $txtBaseUrl.Text.Trim()

        if ($key -eq '') {
            [System.Windows.Forms.MessageBox]::Show($dlg, 'Provider key is required.', 'Missing field', 'OK', 'Warning') | Out-Null
            return
        }
        if ($key -notmatch '^[A-Za-z0-9_\-]+$') {
            [System.Windows.Forms.MessageBox]::Show($dlg, 'Provider key can only contain letters, numbers, "-" and "_".', 'Invalid key', 'OK', 'Warning') | Out-Null
            return
        }
        if ($ExistingKeys -contains $key) {
            [System.Windows.Forms.MessageBox]::Show($dlg, "A provider named '$key' already exists.", 'Duplicate key', 'OK', 'Warning') | Out-Null
            return
        }
        if ($baseUrl -eq '') {
            [System.Windows.Forms.MessageBox]::Show($dlg, 'Base URL is required.', 'Missing field', 'OK', 'Warning') | Out-Null
            return
        }

        $models = New-Object System.Collections.Generic.List[object]
        foreach ($line in ($txtModels.Text -split "`r?`n")) {
            $t = $line.Trim()
            if ($t -eq '') { continue }
            $parts = $t -split '\|', 2
            $id = $parts[0].Trim()
            if ($id -eq '') { continue }
            $name = if ($parts.Count -gt 1) { $parts[1].Trim() } else { $id }
            $models.Add([PSCustomObject]@{ Id = $id; Name = $name })
        }

        $displayName = $txtName.Text.Trim()
        if ($displayName -eq '') { $displayName = $key }

        $script:AddResult = [PSCustomObject]@{
            Key         = $key
            DisplayName = $displayName
            Npm         = $(if ($txtNpm.Text.Trim() -eq '') { '@ai-sdk/openai-compatible' } else { $txtNpm.Text.Trim() })
            BaseUrl     = $baseUrl
            ApiKey      = $txtApiKey.Text
            Models      = $models
        }
        $dlg.Tag = 'ok'
        $dlg.Close()
    })

    $btnCancel.Add_Click({
        $dlg.Tag = 'cancel'
        $dlg.Close()
    })

    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel
    $dlg.ShowDialog() | Out-Null

    if ($dlg.Tag -eq 'ok') { return $script:AddResult }
    return $null
}

function Refresh-ProviderList {
    param([System.Windows.Forms.ListBox]$ListBox, [System.Windows.Forms.Label]$StatusLabel)
    $ListBox.Items.Clear()
    try {
        if (-not (Test-Path -LiteralPath $script:ConfigPath)) {
            $StatusLabel.Text = "Config file not found: $script:ConfigPath"
            return
        }
        $text = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8
        $info = Get-ProviderBlockInfo -Text $text
        foreach ($m in $info.Members) { $ListBox.Items.Add($m.Key) | Out-Null }
        $StatusLabel.Text = "Loaded $($info.Members.Count) provider(s) from $script:ConfigPath"
    } catch {
        $StatusLabel.Text = "Error reading config: $($_.Exception.Message)"
    }
}

function Show-MainWindow {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'OpenCode Provider Manager'
    $form.StartPosition = 'CenterScreen'
    $form.ClientSize = New-Object System.Drawing.Size(680, 420)
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false

    $lblPath = New-Object System.Windows.Forms.Label
    $lblPath.Text = 'Config file:'
    $lblPath.Location = New-Object System.Drawing.Point(12, 15)
    $lblPath.Size = New-Object System.Drawing.Size(70, 20)
    $form.Controls.Add($lblPath)

    $txtPath = New-Object System.Windows.Forms.TextBox
    $txtPath.Location = New-Object System.Drawing.Point(85, 12)
    $txtPath.Size = New-Object System.Drawing.Size(490, 20)
    $txtPath.Text = $script:ConfigPath
    $txtPath.ReadOnly = $true
    $form.Controls.Add($txtPath)

    $btnBrowse = New-Object System.Windows.Forms.Button
    $btnBrowse.Text = 'Browse...'
    $btnBrowse.Location = New-Object System.Drawing.Point(583, 10)
    $btnBrowse.Size = New-Object System.Drawing.Size(85, 24)
    $form.Controls.Add($btnBrowse)

    $lstProviders = New-Object System.Windows.Forms.ListBox
    $lstProviders.Location = New-Object System.Drawing.Point(12, 45)
    $lstProviders.Size = New-Object System.Drawing.Size(656, 300)
    $form.Controls.Add($lstProviders)

    $lblStatus = New-Object System.Windows.Forms.Label
    $lblStatus.Location = New-Object System.Drawing.Point(12, 352)
    $lblStatus.Size = New-Object System.Drawing.Size(656, 20)
    $lblStatus.ForeColor = [System.Drawing.Color]::DimGray
    $form.Controls.Add($lblStatus)

    $btnAdd = New-Object System.Windows.Forms.Button
    $btnAdd.Text = 'Add Provider...'
    $btnAdd.Location = New-Object System.Drawing.Point(12, 380)
    $btnAdd.Size = New-Object System.Drawing.Size(110, 28)
    $form.Controls.Add($btnAdd)

    $btnRemove = New-Object System.Windows.Forms.Button
    $btnRemove.Text = 'Remove Selected'
    $btnRemove.Location = New-Object System.Drawing.Point(130, 380)
    $btnRemove.Size = New-Object System.Drawing.Size(110, 28)
    $form.Controls.Add($btnRemove)

    $btnFetchModels = New-Object System.Windows.Forms.Button
    $btnFetchModels.Text = 'Fetch Models for Selected...'
    $btnFetchModels.Location = New-Object System.Drawing.Point(248, 380)
    $btnFetchModels.Size = New-Object System.Drawing.Size(180, 28)
    $form.Controls.Add($btnFetchModels)

    $btnRefresh = New-Object System.Windows.Forms.Button
    $btnRefresh.Text = 'Refresh'
    $btnRefresh.Location = New-Object System.Drawing.Point(436, 380)
    $btnRefresh.Size = New-Object System.Drawing.Size(90, 28)
    $form.Controls.Add($btnRefresh)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = 'Close'
    $btnClose.Location = New-Object System.Drawing.Point(578, 380)
    $btnClose.Size = New-Object System.Drawing.Size(90, 28)
    $form.Controls.Add($btnClose)

    $btnBrowse.Add_Click({
        $ofd = New-Object System.Windows.Forms.OpenFileDialog
        $ofd.Filter = 'opencode.jsonc|opencode.jsonc|All files|*.*'
        $ofd.Title = 'Locate opencode.jsonc'
        if (Test-Path -LiteralPath $script:ConfigPath) {
            $ofd.InitialDirectory = Split-Path -Parent $script:ConfigPath
        }
        if ($ofd.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
            $script:ConfigPath = $ofd.FileName
            $txtPath.Text = $script:ConfigPath
            Refresh-ProviderList -ListBox $lstProviders -StatusLabel $lblStatus
        }
    })

    $btnRefresh.Add_Click({ Refresh-ProviderList -ListBox $lstProviders -StatusLabel $lblStatus })

    $btnAdd.Add_Click({
        try {
            if (-not (Test-Path -LiteralPath $script:ConfigPath)) {
                [System.Windows.Forms.MessageBox]::Show($form, "Config file not found:`n$script:ConfigPath", 'Not found', 'OK', 'Error') | Out-Null
                return
            }
            $text = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8
            $info = Get-ProviderBlockInfo -Text $text
            $existingKeys = @($info.Members | ForEach-Object { $_.Key })

            $newProvider = Show-AddProviderDialog -ExistingKeys $existingKeys
            if (-not $newProvider) { return }

            $nl = Get-NewlineStyle -Text $text
            $entryText = New-ProviderEntryText -Key $newProvider.Key -DisplayName $newProvider.DisplayName `
                -Npm $newProvider.Npm -BaseUrl $newProvider.BaseUrl -ApiKey $newProvider.ApiKey `
                -Models $newProvider.Models -Newline $nl

            $newText = Add-ProviderEntry -Text $text -ProviderBlock $info -EntryText $entryText -Newline $nl
            $backupPath = Save-ConfigText -Path $script:ConfigPath -Text $newText

            $lblStatus.Text = "Added '$($newProvider.Key)'. Backup: $backupPath"
            Refresh-ProviderList -ListBox $lstProviders -StatusLabel $lblStatus
        } catch {
            [System.Windows.Forms.MessageBox]::Show($form, "Failed to add provider:`n$($_.Exception.Message)", 'Error', 'OK', 'Error') | Out-Null
        }
    })

    $btnRemove.Add_Click({
        if ($lstProviders.SelectedItem -eq $null) {
            [System.Windows.Forms.MessageBox]::Show($form, 'Select a provider to remove first.', 'Nothing selected', 'OK', 'Warning') | Out-Null
            return
        }
        $key = [string]$lstProviders.SelectedItem
        $confirm = [System.Windows.Forms.MessageBox]::Show($form, "Remove provider '$key' from opencode.jsonc?`nA backup of the current file will be created first.", 'Confirm removal', 'YesNo', 'Question')
        if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }

        try {
            $text = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8
            $info = Get-ProviderBlockInfo -Text $text
            $member = $info.Members | Where-Object { $_.Key -eq $key } | Select-Object -First 1
            if (-not $member) {
                [System.Windows.Forms.MessageBox]::Show($form, "Provider '$key' was not found (file may have changed). Refreshing.", 'Not found', 'OK', 'Warning') | Out-Null
                Refresh-ProviderList -ListBox $lstProviders -StatusLabel $lblStatus
                return
            }

            $newText = Remove-ProviderEntry -Text $text -Member $member
            $backupPath = Save-ConfigText -Path $script:ConfigPath -Text $newText

            $lblStatus.Text = "Removed '$key'. Backup: $backupPath"
            Refresh-ProviderList -ListBox $lstProviders -StatusLabel $lblStatus
        } catch {
            [System.Windows.Forms.MessageBox]::Show($form, "Failed to remove provider:`n$($_.Exception.Message)", 'Error', 'OK', 'Error') | Out-Null
        }
    })

    $btnFetchModels.Add_Click({
        if ($lstProviders.SelectedItem -eq $null) {
            [System.Windows.Forms.MessageBox]::Show($form, 'Select a provider first.', 'Nothing selected', 'OK', 'Warning') | Out-Null
            return
        }
        $key = [string]$lstProviders.SelectedItem

        try {
            $text = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8
            $info = Get-ProviderBlockInfo -Text $text
            $provMember = $info.Members | Where-Object { $_.Key -eq $key } | Select-Object -First 1
            if (-not $provMember -or -not $provMember.IsObject) {
                [System.Windows.Forms.MessageBox]::Show($form, "Provider '$key' was not found (file may have changed). Refreshing.", 'Not found', 'OK', 'Warning') | Out-Null
                Refresh-ProviderList -ListBox $lstProviders -StatusLabel $lblStatus
                return
            }

            $provMembers = Get-TopLevelMembers -Text $text -BraceStart $provMember.ObjectStart -BraceEnd $provMember.ObjectEnd
            $optionsMember = $provMembers | Where-Object { $_.Key -eq 'options' } | Select-Object -First 1
            $baseUrl = ''
            $apiKey = ''
            if ($optionsMember -and $optionsMember.IsObject) {
                $optMembers = Get-TopLevelMembers -Text $text -BraceStart $optionsMember.ObjectStart -BraceEnd $optionsMember.ObjectEnd
                $buMember = $optMembers | Where-Object { $_.Key -eq 'baseURL' } | Select-Object -First 1
                $akMember = $optMembers | Where-Object { $_.Key -eq 'apiKey' } | Select-Object -First 1
                if ($buMember) { $baseUrl = Get-MemberStringValue -Text $text -Member $buMember }
                if ($akMember) { $apiKey = Get-MemberStringValue -Text $text -Member $akMember }
            }
            if ($baseUrl -eq '') {
                [System.Windows.Forms.MessageBox]::Show($form, "Provider '$key' has no baseURL to query.", 'No base URL', 'OK', 'Warning') | Out-Null
                return
            }

            $modelsMember = $provMembers | Where-Object { $_.Key -eq 'models' } | Select-Object -First 1
            $existingIds = New-Object 'System.Collections.Generic.HashSet[string]'
            if ($modelsMember -and $modelsMember.IsObject) {
                $existingModelMembers = Get-TopLevelMembers -Text $text -BraceStart $modelsMember.ObjectStart -BraceEnd $modelsMember.ObjectEnd
                foreach ($m in $existingModelMembers) { $null = $existingIds.Add($m.Key) }
            }

            $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
            try {
                $fetched = Get-ProviderLiveModels -BaseUrl $baseUrl -ApiKey $apiKey
            } catch {
                [System.Windows.Forms.MessageBox]::Show($form, "Failed to fetch models from '$key':`n$($_.Exception.Message)", 'Error', 'OK', 'Error') | Out-Null
                return
            } finally {
                $form.Cursor = [System.Windows.Forms.Cursors]::Default
            }

            $candidates = @($fetched | Where-Object { -not $existingIds.Contains($_) })
            if ($candidates.Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show($form, "Fetched $($fetched.Count) model(s) from '$key'; all are already configured.", 'No new models', 'OK', 'Information') | Out-Null
                return
            }

            $chosen = Show-ModelPickerDialog -ModelIds $candidates -Title "Select Models to Add to '$key'"
            if (-not $chosen -or $chosen.Count -eq 0) { return }

            $nl = Get-NewlineStyle -Text $text
            foreach ($id in ($chosen | Sort-Object)) {
                # Re-parse from the current $text each iteration: every insert
                # shifts offsets, and this stays correct without any manual
                # bookkeeping since the file is only ever written once, at
                # the end, after every model has been spliced in and the
                # whole result has passed the JSON validity check.
                $info = Get-ProviderBlockInfo -Text $text
                $provMember = $info.Members | Where-Object { $_.Key -eq $key } | Select-Object -First 1
                $provMembers = Get-TopLevelMembers -Text $text -BraceStart $provMember.ObjectStart -BraceEnd $provMember.ObjectEnd
                $modelsMember = $provMembers | Where-Object { $_.Key -eq 'models' } | Select-Object -First 1

                if (-not $modelsMember -or -not $modelsMember.IsObject) {
                    $bootstrapEntry = New-EmptyModelsBlockEntryText -Newline $nl
                    $text = Add-ProviderEntry -Text $text -ProviderBlock ([PSCustomObject]@{ BraceStart = $provMember.ObjectStart; Members = $provMembers }) -EntryText $bootstrapEntry -Newline $nl
                    $info = Get-ProviderBlockInfo -Text $text
                    $provMember = $info.Members | Where-Object { $_.Key -eq $key } | Select-Object -First 1
                    $provMembers = Get-TopLevelMembers -Text $text -BraceStart $provMember.ObjectStart -BraceEnd $provMember.ObjectEnd
                    $modelsMember = $provMembers | Where-Object { $_.Key -eq 'models' } | Select-Object -First 1
                }

                $existingModelMembers = Get-TopLevelMembers -Text $text -BraceStart $modelsMember.ObjectStart -BraceEnd $modelsMember.ObjectEnd
                $modelEntry = New-ModelItemEntryText -Id $id -Name $id -Newline $nl
                $text = Add-ProviderEntry -Text $text -ProviderBlock ([PSCustomObject]@{ BraceStart = $modelsMember.ObjectStart; Members = $existingModelMembers }) -EntryText $modelEntry -Newline $nl
            }

            $backupPath = Save-ConfigText -Path $script:ConfigPath -Text $text
            $lblStatus.Text = "Added $($chosen.Count) model(s) to '$key'. Backup: $backupPath"
            Refresh-ProviderList -ListBox $lstProviders -StatusLabel $lblStatus
        } catch {
            [System.Windows.Forms.MessageBox]::Show($form, "Failed to fetch/add models:`n$($_.Exception.Message)", 'Error', 'OK', 'Error') | Out-Null
        }
    })

    $btnClose.Add_Click({ $form.Close() })

    Refresh-ProviderList -ListBox $lstProviders -StatusLabel $lblStatus
    [System.Windows.Forms.Application]::Run($form)
}

Show-MainWindow
