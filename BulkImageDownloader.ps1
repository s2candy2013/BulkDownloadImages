[CmdletBinding()]
param([string[]]$Urls, [string[]]$Names, [string]$OutputFolder, [switch]$NoGui)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http

function Get-ImageUrls {
    param([string]$Text)
    [regex]::Matches($Text, '(?is)https?://.*?(?=https?://|\s|$)') |
        ForEach-Object { $_.Value.TrimEnd('.', ',', ';', ')', ']', '}') } |
        Select-Object -Unique
}

function Get-SafeFileName {
    param([Uri]$Uri, [string]$ContentType, [int]$Index)
    $name = [Uri]::UnescapeDataString([IO.Path]::GetFileName($Uri.LocalPath))
    if ([string]::IsNullOrWhiteSpace($name)) { $name = "image-$Index" }
    foreach ($invalidCharacter in [IO.Path]::GetInvalidFileNameChars()) {
        $name = $name.Replace($invalidCharacter, '_')
    }
    if (-not [IO.Path]::GetExtension($name)) {
        $extension = switch -Regex ($ContentType) {
            'image/png' { '.png'; break }
            'image/jpeg' { '.jpg'; break }
            'image/gif' { '.gif'; break }
            'image/webp' { '.webp'; break }
            default { '.img' }
        }
        $name += $extension
    }
    $name
}

function Get-PreferredFileName {
    param([string]$PreferredName, [string]$FallbackName)
    if ([string]::IsNullOrWhiteSpace($PreferredName)) { return $FallbackName }

    $name = [IO.Path]::GetFileName($PreferredName.Trim())
    foreach ($invalidCharacter in [IO.Path]::GetInvalidFileNameChars()) {
        $name = $name.Replace($invalidCharacter, '_')
    }
    if ([string]::IsNullOrWhiteSpace($name)) { return $FallbackName }
    if (-not [IO.Path]::GetExtension($name)) {
        $name += [IO.Path]::GetExtension($FallbackName)
    }
    $name
}

function Get-UniquePath {
    param([string]$Directory, [string]$FileName)
    $candidate = Join-Path $Directory $FileName
    if (-not (Test-Path -LiteralPath $candidate)) { return $candidate }
    $baseName = [IO.Path]::GetFileNameWithoutExtension($FileName)
    $extension = [IO.Path]::GetExtension($FileName)
    $number = 2
    do {
        $candidate = Join-Path $Directory ("{0} ({1}){2}" -f $baseName, $number, $extension)
        $number++
    } while (Test-Path -LiteralPath $candidate)
    $candidate
}

function Invoke-ImageDownloads {
    param([string[]]$ImageUrls, [string[]]$PreferredNames, [string]$DestinationFolder, [scriptblock]$OnProgress)
    if (-not (Test-Path -LiteralPath $DestinationFolder -PathType Container)) {
        New-Item -ItemType Directory -Path $DestinationFolder -Force | Out-Null
    }
    $client = [Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromMinutes(5)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('BulkImageDownloader/1.0')
    $results = [Collections.Generic.List[object]]::new()
    try {
        for ($index = 0; $index -lt $ImageUrls.Count; $index++) {
            $url = $ImageUrls[$index]
            $displayIndex = $index + 1
            & $OnProgress $displayIndex $ImageUrls.Count "Downloading $displayIndex of $($ImageUrls.Count)..."
            try {
                $uri = [Uri]$url
                $response = $client.GetAsync($uri).GetAwaiter().GetResult()
                try {
                    [void]$response.EnsureSuccessStatusCode()
                    $defaultName = Get-SafeFileName $uri $response.Content.Headers.ContentType.MediaType $displayIndex
                    $preferredName = if ($null -ne $PreferredNames -and $index -lt $PreferredNames.Count) { $PreferredNames[$index] } else { '' }
                    $name = Get-PreferredFileName $preferredName $defaultName
                    $path = Get-UniquePath $DestinationFolder $name
                    [IO.File]::WriteAllBytes($path, $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult())
                    $results.Add([pscustomobject]@{ Url = $url; Success = $true; Message = "Saved $([IO.Path]::GetFileName($path))" })
                } finally { $response.Dispose() }
            } catch {
                $results.Add([pscustomobject]@{ Url = $url; Success = $false; Message = $_.Exception.Message })
            }
        }
    } finally { $client.Dispose() }
    $results
}

function Start-Gui {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()

    $form = [Windows.Forms.Form]@{
        Text = 'Bulk Image Downloader'; Size = [Drawing.Size]::new(900, 620)
        MinimumSize = [Drawing.Size]::new(700, 500); StartPosition = 'CenterScreen'
    }
    $namesLabel = [Windows.Forms.Label]@{ Text = 'Optional filenames'; Location = [Drawing.Point]::new(18, 18); AutoSize = $true }
    $urlsLabel = [Windows.Forms.Label]@{ Text = 'Image URLs'; Location = [Drawing.Point]::new(302, 18); AutoSize = $true }
    $hintLabel = [Windows.Forms.Label]@{ Text = 'Each name line maps to the matching URL. Leave a name blank to keep the URL filename; URLs may be directly separated by http.'; Location = [Drawing.Point]::new(18, 42); AutoSize = $true }
    $namesBox = [Windows.Forms.TextBox]@{
        Location = [Drawing.Point]::new(18, 66); Size = [Drawing.Size]::new(270, 220)
        Multiline = $true; ScrollBars = 'Vertical'; Anchor = 'Top,Left'
    }
    $urlsBox = [Windows.Forms.TextBox]@{
        Location = [Drawing.Point]::new(302, 66); Size = [Drawing.Size]::new(576, 220)
        Multiline = $true; ScrollBars = 'Vertical'; Anchor = 'Top,Left,Right'
    }
    $folderLabel = [Windows.Forms.Label]@{ Text = 'Save images to'; Location = [Drawing.Point]::new(18, 306); AutoSize = $true }
    $folderBox = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(18, 330); Size = [Drawing.Size]::new(620, 28); Anchor = 'Top,Left,Right' }
    $browseButton = [Windows.Forms.Button]@{ Text = 'Browse...'; Location = [Drawing.Point]::new(648, 328); Size = [Drawing.Size]::new(96, 30); Anchor = 'Top,Right' }
    $downloadButton = [Windows.Forms.Button]@{ Text = 'Download Images'; Location = [Drawing.Point]::new(18, 374); Size = [Drawing.Size]::new(150, 34) }
    $progress = [Windows.Forms.ProgressBar]@{ Location = [Drawing.Point]::new(184, 379); Size = [Drawing.Size]::new(560, 23); Anchor = 'Top,Left,Right' }
    $status = [Windows.Forms.Label]@{ Text = 'Ready'; Location = [Drawing.Point]::new(18, 422); AutoSize = $true }
    $resultsBox = [Windows.Forms.TextBox]@{
        Location = [Drawing.Point]::new(18, 448); Size = [Drawing.Size]::new(726, 120)
        Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; Anchor = 'Top,Bottom,Left,Right'
    }
    $form.Controls.AddRange(@($namesLabel, $urlsLabel, $hintLabel, $namesBox, $urlsBox, $folderLabel, $folderBox, $browseButton, $downloadButton, $progress, $status, $resultsBox))

    $browseButton.Add_Click({
        $dialog = [Windows.Forms.FolderBrowserDialog]::new()
        $dialog.Description = 'Choose where to save downloaded images'
        if (-not [string]::IsNullOrWhiteSpace($folderBox.Text) -and (Test-Path -LiteralPath $folderBox.Text -PathType Container)) {
            $dialog.SelectedPath = $folderBox.Text
        }
        if ($dialog.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) { $folderBox.Text = $dialog.SelectedPath }
        $dialog.Dispose()
    })
    $downloadButton.Add_Click({
        $imageUrls = @(Get-ImageUrls -Text $urlsBox.Text)
        $preferredNames = @($namesBox.Lines)
        if ($imageUrls.Count -eq 0) {
            [Windows.Forms.MessageBox]::Show('Paste at least one valid URL starting with http or https.', 'No URLs found', 'OK', 'Warning') | Out-Null
            return
        }
        if ([string]::IsNullOrWhiteSpace($folderBox.Text)) {
            [Windows.Forms.MessageBox]::Show('Select an output folder before downloading.', 'Output folder needed', 'OK', 'Warning') | Out-Null
            return
        }
        $downloadButton.Enabled = $false
        $browseButton.Enabled = $false
        $resultsBox.Clear()
        $progress.Value = 0
        $progress.Maximum = $imageUrls.Count
        try {
            $results = Invoke-ImageDownloads -ImageUrls $imageUrls -PreferredNames $preferredNames -DestinationFolder $folderBox.Text -OnProgress {
                param($current, $total, $message)
                $progress.Value = $current - 1
                $status.Text = $message
                [Windows.Forms.Application]::DoEvents()
            }
            foreach ($result in $results) {
                $prefix = if ($result.Success) { 'OK' } else { 'FAILED' }
                $resultsBox.AppendText("[$prefix] $($result.Message)`r`n$($result.Url)`r`n`r`n")
            }
            $successes = @($results | Where-Object Success).Count
            $progress.Value = $progress.Maximum
            $status.Text = "Finished: $successes of $($imageUrls.Count) images downloaded."
        } catch {
            $status.Text = "Download stopped: $($_.Exception.Message)"
        } finally {
            $downloadButton.Enabled = $true
            $browseButton.Enabled = $true
        }
    })
    [void]$form.ShowDialog()
    $form.Dispose()
}

if ($NoGui) {
    if (-not $Urls -or [string]::IsNullOrWhiteSpace($OutputFolder)) {
        throw 'For non-GUI use, supply both -Urls and -OutputFolder.'
    }
    $imageUrls = @($Urls | ForEach-Object { Get-ImageUrls -Text $_ })
    Invoke-ImageDownloads -ImageUrls $imageUrls -PreferredNames $Names -DestinationFolder $OutputFolder -OnProgress {
        param($current, $total, $message)
        Write-Host $message
    }
} else { Start-Gui }
