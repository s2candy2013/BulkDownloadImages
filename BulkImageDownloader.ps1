[CmdletBinding()]
param(
    [string[]]$Urls,
    [string[]]$Names,
    [string]$OutputFolder,
    [string]$AuthOrigin,
    [string]$Cookie,
    [string]$Authorization,
    [string]$Referer,
    [string[]]$Headers,
    [switch]$NoGui
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http

$script:GeneralHeaderNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($safeName in @('User-Agent', 'Accept', 'Accept-Language')) {
    [void]$script:GeneralHeaderNames.Add($safeName)
}

function Get-ImageUrls {
    param([string]$Text)
    [regex]::Matches($Text, '(?is)https?://.*?(?=https?://|\s|$)') |
        ForEach-Object { $_.Value.TrimEnd('.', ',', ';', ')', ']', '}') } |
        Select-Object -Unique
}

function ConvertTo-NormalizedSingleLineHeader {
    param([string]$RawValue, [string]$ExpectedHeaderName)
    if ([string]::IsNullOrWhiteSpace($RawValue)) { return '' }
    $normalized = $RawValue.Replace("`r", '').Replace("`n", '').Trim()
    if (-not [string]::IsNullOrEmpty($ExpectedHeaderName)) {
        $prefix = "${ExpectedHeaderName}:"
        if ($normalized.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            $normalized = $normalized.Substring($prefix.Length).Trim()
        }
    }
    $normalized
}

function Resolve-TrustedHttpsOrigin {
    param([string]$RawOrigin)
    $normalized = ConvertTo-NormalizedSingleLineHeader $RawOrigin ''
    if ([string]::IsNullOrEmpty($normalized)) { return $null }

    [Uri]$parsed = $null
    if (-not [Uri]::TryCreate($normalized, [UriKind]::Absolute, [ref]$parsed)) {
        throw "Invalid Auth origin (expected an HTTPS origin such as 'https://example.com'): $normalized"
    }
    if (-not [string]::Equals($parsed.Scheme, [Uri]::UriSchemeHttps, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Auth origin must use https:// so credentials are not sent in cleartext: $normalized"
    }
    if ([string]::IsNullOrWhiteSpace($parsed.Host)) {
        throw "Auth origin must include a host name: $normalized"
    }

    $port = if ($parsed.IsDefaultPort) { -1 } else { $parsed.Port }
    ([UriBuilder]::new([Uri]::UriSchemeHttps, $parsed.Host, $port)).Uri
}

function Get-CanonicalHost {
    param([string]$HostName)
    if ([string]::IsNullOrWhiteSpace($HostName)) { return '' }
    $trimmed = $HostName.Trim()
    try {
        $idn = [Globalization.IdnMapping]::new()
        return $idn.GetAscii($trimmed).ToLowerInvariant()
    } catch {
        return $trimmed.ToLowerInvariant()
    }
}

function Get-CanonicalOriginKey {
    param([Uri]$Uri)
    if ($null -eq $Uri) { return '' }
    '{0}://{1}:{2}' -f $Uri.Scheme.ToLowerInvariant(), (Get-CanonicalHost $Uri.Host), $Uri.Port
}

function Test-SameOrigin {
    param([Uri]$Left, [Uri]$Right)
    if ($null -eq $Left -or $null -eq $Right) { return $false }
    [string]::Equals($Left.Scheme, $Right.Scheme, [StringComparison]::OrdinalIgnoreCase) -and
        [string]::Equals((Get-CanonicalHost $Left.Host), (Get-CanonicalHost $Right.Host), [StringComparison]::OrdinalIgnoreCase) -and
        ($Left.Port -eq $Right.Port)
}

function Get-SanitizedReferer {
    param([string]$RefererValue, [Uri]$TargetUri, [Uri]$TrustedOrigin = $null)
    if ([string]::IsNullOrWhiteSpace($RefererValue)) { return '' }

    [Uri]$refererUri = $null
    if (-not [Uri]::TryCreate($RefererValue, [UriKind]::Absolute, [ref]$refererUri)) { return '' }
    if (-not [string]::Equals($refererUri.Scheme, [Uri]::UriSchemeHttp, [StringComparison]::OrdinalIgnoreCase) -and
        -not [string]::Equals($refererUri.Scheme, [Uri]::UriSchemeHttps, [StringComparison]::OrdinalIgnoreCase)) {
        return ''
    }

    $isHttpsReferer = [string]::Equals($refererUri.Scheme, [Uri]::UriSchemeHttps, [StringComparison]::OrdinalIgnoreCase)
    $isHttpTarget = [string]::Equals($TargetUri.Scheme, [Uri]::UriSchemeHttp, [StringComparison]::OrdinalIgnoreCase)
    if ($isHttpsReferer -and $isHttpTarget) { return '' }

    $builder = [UriBuilder]::new($refererUri)
    $builder.UserName = ''
    $builder.Password = ''
    $builder.Fragment = ''
    if ($refererUri.IsDefaultPort) { $builder.Port = -1 }
    $allowFullReferer = (Test-SameOrigin $TargetUri $refererUri) -or
        ($null -ne $TrustedOrigin -and (Test-SameOrigin $TargetUri $TrustedOrigin))
    if (-not $allowFullReferer) {
        $builder.Path = '/'
        $builder.Query = ''
    }
    $builder.Uri.AbsoluteUri
}

function Get-DefaultCookiePath {
    param([Uri]$RequestUri)
    $uriPath = if ($null -eq $RequestUri) { '/' } else { $RequestUri.AbsolutePath }
    if ([string]::IsNullOrEmpty($uriPath) -or -not $uriPath.StartsWith('/', [StringComparison]::Ordinal)) { return '/' }
    $lastSlash = $uriPath.LastIndexOf('/')
    if ($lastSlash -le 0) { return '/' }
    $uriPath.Substring(0, $lastSlash)
}

function Test-CookiePathMatch {
    param([string]$RequestPath, [string]$CookiePath)
    if ([string]::IsNullOrEmpty($CookiePath) -or $CookiePath -eq '/') { return $true }
    $path = if ([string]::IsNullOrEmpty($RequestPath)) { '/' } else { $RequestPath }
    if ([string]::Equals($path, $CookiePath, [StringComparison]::Ordinal)) { return $true }
    if ($CookiePath.EndsWith('/', [StringComparison]::Ordinal)) {
        return $path.StartsWith($CookiePath, [StringComparison]::Ordinal)
    }
    $path.StartsWith("$CookiePath/", [StringComparison]::Ordinal)
}

function Merge-CookieHeader {
    param(
        [string]$ManualCookieHeader,
        [Collections.Generic.List[object]]$SessionCookies,
        [Uri]$TargetUri
    )
    $now = [DateTimeOffset]::UtcNow
    $requestPath = if ($null -eq $TargetUri) { '/' } else { $TargetUri.AbsolutePath }

    $activeSession = [Collections.Generic.List[object]]::new()
    $overriddenOrDeleted = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)

    if ($null -ne $SessionCookies) {
        $isHttpsTarget = $null -ne $TargetUri -and [string]::Equals($TargetUri.Scheme, [Uri]::UriSchemeHttps, [StringComparison]::OrdinalIgnoreCase)
        foreach ($entry in $SessionCookies) {
            if (-not (Test-CookiePathMatch $requestPath $entry.Path)) { continue }
            if ($entry.Secure -and -not $isHttpsTarget) { continue }
            [void]$overriddenOrDeleted.Add($entry.Name)
            $isExpired = $entry.Expired -or ($null -ne $entry.ExpiresAt -and $entry.ExpiresAt -le $now)
            if (-not $isExpired) {
                $activeSession.Add($entry)
            }
        }
    }

    $sortedSession = @($activeSession | Sort-Object { -$_.Path.Length })
    $segments = [Collections.Generic.List[string]]::new()

    if (-not [string]::IsNullOrWhiteSpace($ManualCookieHeader)) {
        foreach ($part in $ManualCookieHeader.Split(';')) {
            $trimmed = $part.Trim()
            if ([string]::IsNullOrEmpty($trimmed)) { continue }
            $eqIndex = $trimmed.IndexOf('=')
            if ($eqIndex -le 0) {
                $segments.Add($trimmed)
                continue
            }
            $name = $trimmed.Substring(0, $eqIndex).Trim()
            if ($overriddenOrDeleted.Contains($name)) { continue }
            $segments.Add($trimmed)
        }
    }

    foreach ($entry in $sortedSession) {
        $segments.Add("$($entry.Name)=$($entry.Value)")
    }

    ($segments -join '; ')
}

function Update-OriginSessionCookies {
    param(
        [Net.Http.HttpResponseMessage]$Response,
        [Uri]$ResponseUri,
        [pscustomobject]$Config
    )
    if ($null -eq $Response -or $null -eq $ResponseUri -or $null -eq $Config -or $null -eq $Config.OriginSessionCookies) { return }

    [Collections.Generic.IEnumerable[string]]$setCookieValues = $null
    if (-not $Response.Headers.TryGetValues('Set-Cookie', [ref]$setCookieValues)) { return }

    $originKey = Get-CanonicalOriginKey $ResponseUri
    $originJar = $null
    if (-not $Config.OriginSessionCookies.TryGetValue($originKey, [ref]$originJar)) {
        $originJar = [Collections.Generic.List[object]]::new()
        $Config.OriginSessionCookies[$originKey] = $originJar
    }

    $responseHost = Get-CanonicalHost $ResponseUri.Host
    foreach ($rawSetCookie in $setCookieValues) {
        if ([string]::IsNullOrWhiteSpace($rawSetCookie)) { continue }
        $parts = $rawSetCookie.Split(';')
        $nameValue = $parts[0].Trim()
        $eqIndex = $nameValue.IndexOf('=')
        if ($eqIndex -le 0) { continue }
        $name = $nameValue.Substring(0, $eqIndex).Trim()
        $value = $nameValue.Substring($eqIndex + 1).Trim()
        if ([string]::IsNullOrEmpty($name)) { continue }

        $domainAllowed = $true
        $hostOnly = $true
        $isSecure = $false
        $cookieDomain = $responseHost
        $cookiePath = Get-DefaultCookiePath $ResponseUri
        $hasMaxAge = $false
        [long]$maxAgeSeconds = 0
        $expiresFromAttr = $null

        for ($i = 1; $i -lt $parts.Length; $i++) {
            $attr = $parts[$i].Trim()
            if ([string]::Equals($attr, 'Secure', [StringComparison]::OrdinalIgnoreCase)) {
                $isSecure = $true
                continue
            }
            $attrEq = $attr.IndexOf('=')
            if ($attrEq -le 0) { continue }
            $attrName = $attr.Substring(0, $attrEq).Trim()
            $attrVal = $attr.Substring($attrEq + 1).Trim()
            if ([string]::Equals($attrName, 'Domain', [StringComparison]::OrdinalIgnoreCase)) {
                $normalizedDomain = Get-CanonicalHost ($attrVal.TrimStart('.'))
                $domainAllowed = (-not [string]::IsNullOrEmpty($normalizedDomain)) -and (
                    [string]::Equals($responseHost, $normalizedDomain, [StringComparison]::OrdinalIgnoreCase) -or
                    $responseHost.EndsWith(".$normalizedDomain", [StringComparison]::OrdinalIgnoreCase)
                )
                if ($domainAllowed) {
                    $hostOnly = $false
                    $cookieDomain = $normalizedDomain
                }
            } elseif ([string]::Equals($attrName, 'Path', [StringComparison]::OrdinalIgnoreCase)) {
                if (-not [string]::IsNullOrEmpty($attrVal) -and $attrVal.StartsWith('/', [StringComparison]::Ordinal)) {
                    $cookiePath = $attrVal
                }
            } elseif ([string]::Equals($attrName, 'Max-Age', [StringComparison]::OrdinalIgnoreCase)) {
                [long]$parsedMaxAge = 0
                if ([long]::TryParse($attrVal, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsedMaxAge)) {
                    $hasMaxAge = $true
                    $maxAgeSeconds = $parsedMaxAge
                }
            } elseif ([string]::Equals($attrName, 'Expires', [StringComparison]::OrdinalIgnoreCase)) {
                [DateTimeOffset]$parsedExpires = [DateTimeOffset]::MinValue
                if ([DateTimeOffset]::TryParse($attrVal, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsedExpires)) {
                    $expiresFromAttr = $parsedExpires
                }
            }
        }

        if (-not $domainAllowed) { continue }

        $effectiveExpires = $null
        $expired = $false
        $now = [DateTimeOffset]::UtcNow
        if ($hasMaxAge) {
            if ($maxAgeSeconds -le 0) {
                $expired = $true
                $effectiveExpires = [DateTimeOffset]::MinValue
            } else {
                $maxRemainingSeconds = [long]([DateTimeOffset]::MaxValue - $now).TotalSeconds - 1
                $effectiveExpires = if ($maxAgeSeconds -ge $maxRemainingSeconds) { [DateTimeOffset]::MaxValue } else { $now.AddSeconds($maxAgeSeconds) }
            }
        } elseif ($null -ne $expiresFromAttr) {
            $effectiveExpires = $expiresFromAttr
            if ($expiresFromAttr -le $now) {
                $expired = $true
            }
        }

        $existing = $null
        foreach ($item in $originJar) {
            if ([string]::Equals($item.Name, $name, [StringComparison]::Ordinal) -and
                [string]::Equals($item.Path, $cookiePath, [StringComparison]::Ordinal) -and
                [string]::Equals($item.Domain, $cookieDomain, [StringComparison]::OrdinalIgnoreCase) -and
                ($item.HostOnly -eq $hostOnly)) {
                $existing = $item
                break
            }
        }

        if ($null -ne $existing) {
            $existing.Value = $value
            $existing.Secure = $isSecure
            $existing.ExpiresAt = $effectiveExpires
            $existing.Expired = $expired
        } else {
            $originJar.Add([pscustomobject]@{
                Name = $name
                Value = $value
                Domain = $cookieDomain
                HostOnly = $hostOnly
                Path = $cookiePath
                Secure = $isSecure
                ExpiresAt = $effectiveExpires
                Expired = $expired
            })
        }
    }
}

function Set-RequestHeaders {
    param(
        [Net.Http.HttpRequestMessage]$Request,
        [pscustomobject]$Config
    )
    foreach ($pair in $Config.GeneralHeaders.GetEnumerator()) {
        [void]$Request.Headers.Remove($pair.Key)
        if (-not $Request.Headers.TryAddWithoutValidation($pair.Key, $pair.Value)) {
            throw "Header could not be applied to GET request: $($pair.Key)"
        }
    }

    $effectiveReferer = Get-SanitizedReferer $Config.Referer $Request.RequestUri $Config.TrustedOrigin
    if (-not [string]::IsNullOrEmpty($effectiveReferer)) {
        [void]$Request.Headers.Remove('Referer')
        if (-not $Request.Headers.TryAddWithoutValidation('Referer', $effectiveReferer)) {
            throw 'Header could not be applied to GET request: Referer'
        }
    }

    $manualCookie = ''
    if ($null -ne $Config.TrustedOrigin -and (Test-SameOrigin $Request.RequestUri $Config.TrustedOrigin)) {
        foreach ($pair in $Config.CredentialHeaders.GetEnumerator()) {
            if ([string]::Equals($pair.Key, 'Cookie', [StringComparison]::OrdinalIgnoreCase)) {
                $manualCookie = $pair.Value
                continue
            }
            [void]$Request.Headers.Remove($pair.Key)
            if (-not $Request.Headers.TryAddWithoutValidation($pair.Key, $pair.Value)) {
                throw "Header could not be applied to GET request: $($pair.Key)"
            }
        }
    }

    $originJar = $null
    if ($null -ne $Config.OriginSessionCookies) {
        [void]$Config.OriginSessionCookies.TryGetValue((Get-CanonicalOriginKey $Request.RequestUri), [ref]$originJar)
    }

    $mergedCookie = Merge-CookieHeader $manualCookie $originJar $Request.RequestUri
    if (-not [string]::IsNullOrEmpty($mergedCookie)) {
        [void]$Request.Headers.Remove('Cookie')
        if (-not $Request.Headers.TryAddWithoutValidation('Cookie', $mergedCookie)) {
            throw 'Header could not be applied to GET request: Cookie'
        }
    }
}

function Get-RequestConfig {
    param(
        [string]$TrustedOriginText,
        [string]$CookieHeader,
        [string]$AuthorizationHeader,
        [string]$RefererHeader,
        [string[]]$ExtraHeaderLines
    )
    $trustedOrigin = Resolve-TrustedHttpsOrigin $TrustedOriginText
    $allHeaders = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)

    if ($null -ne $ExtraHeaderLines) {
        foreach ($entry in $ExtraHeaderLines) {
            if ([string]::IsNullOrWhiteSpace($entry)) { continue }
            foreach ($rawLine in ($entry -split "\r?\n")) {
                $line = $rawLine.Trim()
                if ([string]::IsNullOrEmpty($line)) { continue }
                $colonIndex = $line.IndexOf(':')
                if ($colonIndex -le 0) {
                    throw "Invalid extra header line (expected 'Header-Name: value'): $line"
                }
                $name = $line.Substring(0, $colonIndex).Trim()
                $value = $line.Substring($colonIndex + 1).Trim()
                if ($name -notmatch "^[!#$%&'*+\-.^_``|~0-9A-Za-z]+$") {
                    throw "Invalid HTTP header name: $name"
                }
                if ([string]::Equals($name, 'Accept-Encoding', [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'Accept-Encoding is managed automatically (gzip, deflate); remove it from Extra headers.'
                }
                if ([string]::Equals($name, 'Host', [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'Host header cannot be overridden; specify the target host in the URL instead.'
                }
                $allHeaders[$name] = $value
            }
        }
    }

    $normalizedCookie = ConvertTo-NormalizedSingleLineHeader $CookieHeader 'Cookie'
    if (-not [string]::IsNullOrEmpty($normalizedCookie)) { $allHeaders['Cookie'] = $normalizedCookie }

    $normalizedAuth = ConvertTo-NormalizedSingleLineHeader $AuthorizationHeader 'Authorization'
    if (-not [string]::IsNullOrEmpty($normalizedAuth)) { $allHeaders['Authorization'] = $normalizedAuth }

    $normalizedReferer = ConvertTo-NormalizedSingleLineHeader $RefererHeader 'Referer'
    if (-not [string]::IsNullOrEmpty($normalizedReferer)) { $allHeaders['Referer'] = $normalizedReferer }

    $generalHeaders = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    $credentialHeaders = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    $refererValue = ''

    foreach ($pair in $allHeaders.GetEnumerator()) {
        if ([string]::Equals($pair.Key, 'Referer', [StringComparison]::OrdinalIgnoreCase)) {
            $refererValue = $pair.Value
        } elseif ($script:GeneralHeaderNames.Contains($pair.Key)) {
            $generalHeaders[$pair.Key] = $pair.Value
        } else {
            $credentialHeaders[$pair.Key] = $pair.Value
        }
    }

    $credentialHeaderCount = $credentialHeaders.get_Count()
    if ($credentialHeaderCount -gt 0 -and $null -eq $trustedOrigin) {
        throw 'Specify a trusted HTTPS Auth origin (e.g. https://example.com) when sending Cookie, Authorization, or custom headers.'
    }

    if (-not $generalHeaders.ContainsKey('User-Agent')) {
        $generalHeaders['User-Agent'] = 'BulkImageDownloader/1.0'
    }

    $hasCredentials = ($credentialHeaderCount -gt 0)
    $config = [pscustomobject]@{
        TrustedOrigin = $trustedOrigin
        GeneralHeaders = $generalHeaders
        CredentialHeaders = $credentialHeaders
        Referer = $refererValue
        OriginSessionCookies = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
        HasCredentialHeaders = $hasCredentials
    }

    $probeUri = if ($null -ne $trustedOrigin) { $trustedOrigin } else { [Uri]'https://example.invalid/' }
    $probeRequest = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $probeUri)
    try {
        Set-RequestHeaders -Request $probeRequest -Config $config
    } finally {
        $probeRequest.Dispose()
    }

    $config
}

function New-ConfiguredHttpClient {
    param([pscustomobject]$Config)
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    $handler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
    try {
        $currentProtocol = [Net.ServicePointManager]::SecurityProtocol
        if ($currentProtocol -ne [Net.SecurityProtocolType]0 -and ($currentProtocol -band [Net.SecurityProtocolType]::Tls12) -eq 0) {
            $protocols = [Security.Authentication.SslProtocols]::Tls12
            if ([Enum]::IsDefined([Security.Authentication.SslProtocols], 'Tls13')) {
                $protocols = $protocols -bor [Security.Authentication.SslProtocols]::Tls13
            }
            $handler.SslProtocols = $protocols
        }
    } catch {
    }

    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromMinutes(5)
    $client
}

function Assert-SupportedContentEncoding {
    param([Net.Http.HttpResponseMessage]$Response)
    if ($null -eq $Response -or $null -eq $Response.Content) { return }
    $unsupported = @($Response.Content.Headers.ContentEncoding | Where-Object {
        -not [string]::IsNullOrWhiteSpace($_) -and -not [string]::Equals($_, 'identity', [StringComparison]::OrdinalIgnoreCase)
    })
    if ($unsupported.Count -gt 0) {
        throw "Unsupported response Content-Encoding: $($unsupported -join ', ')"
    }
}

function Invoke-SafeDownloadPayload {
    param(
        [Net.Http.HttpClient]$Client,
        [Uri]$InitialUri,
        [pscustomobject]$Config
    )
    $cts = if ($Client.Timeout -ne [Threading.Timeout]::InfiniteTimeSpan -and $Client.Timeout -gt [TimeSpan]::Zero) {
        [Threading.CancellationTokenSource]::new($Client.Timeout)
    } else {
        [Threading.CancellationTokenSource]::new()
    }
    try {
        $currentUri = $InitialUri
        $redirectCodes = @(300, 301, 302, 303, 307, 308)
        for ($hop = 0; $hop -le 10; $hop++) {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $currentUri)
            try {
                Set-RequestHeaders -Request $request -Config $Config
                $response = $Client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token).GetAwaiter().GetResult()
            } finally {
                $request.Dispose()
            }

            Update-OriginSessionCookies -Response $response -ResponseUri $currentUri -Config $Config

            if ($redirectCodes -contains [int]$response.StatusCode -and $null -ne $response.Headers.Location) {
                $location = $response.Headers.Location
                $nextUri = if ($location.IsAbsoluteUri) { $location } else { [Uri]::new($currentUri, $location) }
                $response.Dispose()

                if (-not [string]::Equals($nextUri.Scheme, [Uri]::UriSchemeHttp, [StringComparison]::OrdinalIgnoreCase) -and
                    -not [string]::Equals($nextUri.Scheme, [Uri]::UriSchemeHttps, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "Blocked redirect to unsupported URI scheme: $($nextUri.Scheme)"
                }
                if ([string]::Equals($currentUri.Scheme, [Uri]::UriSchemeHttps, [StringComparison]::OrdinalIgnoreCase) -and
                    [string]::Equals($nextUri.Scheme, [Uri]::UriSchemeHttp, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "Blocked insecure redirect downgrade from HTTPS to HTTP: $nextUri"
                }
                $currentUri = $nextUri
                continue
            }

            try {
                [void]$response.EnsureSuccessStatusCode()
                Assert-SupportedContentEncoding -Response $response
                $contentType = if ($null -ne $response.Content.Headers.ContentType) { $response.Content.Headers.ContentType.MediaType } else { '' }
                $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
                $bufferStream = [IO.MemoryStream]::new()
                $disposeStreamAction = [Delegate]::CreateDelegate([Action], $stream, 'Dispose')
                $disposeResponseAction = [Delegate]::CreateDelegate([Action], $response, 'Dispose')
                $regStream = $cts.Token.Register($disposeStreamAction)
                $regResponse = $cts.Token.Register($disposeResponseAction)
                try {
                    $buffer = [byte[]]::new(81920)
                    try {
                        while ($true) {
                            $cts.Token.ThrowIfCancellationRequested()
                            $read = $stream.ReadAsync($buffer, 0, $buffer.Length, $cts.Token).GetAwaiter().GetResult()
                            if ($read -le 0) { break }
                            $bufferStream.Write($buffer, 0, $read)
                        }
                    } catch {
                        if ($cts.IsCancellationRequested) {
                            throw [TimeoutException]::new("The download timed out while reading response body from $currentUri")
                        }
                        throw
                    }
                    return [pscustomobject]@{
                        Bytes = $bufferStream.ToArray()
                        ContentType = $contentType
                        FinalUri = $currentUri
                    }
                } finally {
                    $regStream.Dispose()
                    $regResponse.Dispose()
                    $bufferStream.Dispose()
                    $stream.Dispose()
                }
            } finally {
                $response.Dispose()
            }
        }
        throw "Too many redirects while downloading $InitialUri"
    } finally {
        $cts.Dispose()
    }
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
    param(
        [string[]]$ImageUrls,
        [string[]]$PreferredNames,
        [string]$DestinationFolder,
        [string]$TrustedOriginText,
        [string]$CookieHeader,
        [string]$AuthorizationHeader,
        [string]$RefererHeader,
        [string[]]$ExtraHeaderLines,
        [scriptblock]$OnProgress
    )
    if (-not (Test-Path -LiteralPath $DestinationFolder -PathType Container)) {
        New-Item -ItemType Directory -Path $DestinationFolder -Force | Out-Null
    }
    $config = Get-RequestConfig `
        -TrustedOriginText $TrustedOriginText `
        -CookieHeader $CookieHeader `
        -AuthorizationHeader $AuthorizationHeader `
        -RefererHeader $RefererHeader `
        -ExtraHeaderLines $ExtraHeaderLines
    $client = New-ConfiguredHttpClient -Config $config
    $results = [Collections.Generic.List[object]]::new()
    try {
        for ($index = 0; $index -lt $ImageUrls.Count; $index++) {
            $url = $ImageUrls[$index]
            $displayIndex = $index + 1
            & $OnProgress $displayIndex $ImageUrls.Count "Downloading $displayIndex of $($ImageUrls.Count)..."
            try {
                $uri = [Uri]$url
                $payload = Invoke-SafeDownloadPayload -Client $client -InitialUri $uri -Config $config
                $defaultName = Get-SafeFileName $uri $payload.ContentType $displayIndex
                $preferredName = if ($null -ne $PreferredNames -and $index -lt $PreferredNames.Count) { $PreferredNames[$index] } else { '' }
                $name = Get-PreferredFileName $preferredName $defaultName
                $path = Get-UniquePath $DestinationFolder $name
                [IO.File]::WriteAllBytes($path, $payload.Bytes)
                $results.Add([pscustomobject]@{ Url = $url; Success = $true; Message = "Saved $([IO.Path]::GetFileName($path))" })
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

    $authGroupBoxTop = 312
    $authSectionHeight = 220
    $authSectionSpacing = 228
    $minimumBottomPanelHeight = 250
    $collapsedMinimumHeight = 520
    $state = @{
        AuthExpanded = $false
        AdjustingLayout = $false
        CollapsedHeight = 0
        CollapsedTop = 0
        HasSavedBounds = $false
    }

    $form = [Windows.Forms.Form]@{
        Text = 'Bulk Image Downloader'; ClientSize = [Drawing.Size]::new(880, 590)
        MinimumSize = [Drawing.Size]::new(720, $collapsedMinimumHeight); StartPosition = 'CenterScreen'
    }
    $namesLabel = [Windows.Forms.Label]@{ Text = 'Optional filenames'; Location = [Drawing.Point]::new(18, 18); AutoSize = $true }
    $urlsLabel = [Windows.Forms.Label]@{ Text = 'Image URLs'; Location = [Drawing.Point]::new(302, 18); AutoSize = $true }
    $hintLabel = [Windows.Forms.Label]@{ Text = 'Each name line maps to the matching URL. Leave a name blank to keep the URL filename; URLs may be directly separated by http.'; Location = [Drawing.Point]::new(18, 42); AutoSize = $true }
    $namesBox = [Windows.Forms.TextBox]@{
        Location = [Drawing.Point]::new(18, 66); Size = [Drawing.Size]::new(270, 200)
        Multiline = $true; ScrollBars = 'Vertical'; Anchor = 'Top,Left'
    }
    $urlsBox = [Windows.Forms.TextBox]@{
        Location = [Drawing.Point]::new(302, 66); Size = [Drawing.Size]::new(560, 200)
        Multiline = $true; ScrollBars = 'Vertical'; Anchor = 'Top,Left,Right'
    }

    $authToggleButton = [Windows.Forms.Button]@{
        Text = '[+] Auth && Headers (Cookie, Authorization, Referer...)'
        Location = [Drawing.Point]::new(18, 278); Size = [Drawing.Size]::new(340, 26)
        TextAlign = 'MiddleLeft'
    }
    $clearAuthButton = [Windows.Forms.Button]@{
        Text = 'Clear auth'; Location = [Drawing.Point]::new(366, 278); Size = [Drawing.Size]::new(88, 26); Enabled = $false
    }
    $authActiveLabel = [Windows.Forms.Label]@{
        Text = ''; Location = [Drawing.Point]::new(464, 284); AutoSize = $true; ForeColor = [Drawing.SystemColors]::GrayText
    }

    $authGroupBox = [Windows.Forms.GroupBox]@{
        Text = 'Request Authentication && Headers (optional)'
        Location = [Drawing.Point]::new(18, $authGroupBoxTop); Size = [Drawing.Size]::new(844, $authSectionHeight)
        Anchor = 'Top,Left,Right'; Visible = $false
    }
    $authOriginLabel = [Windows.Forms.Label]@{ Text = 'Auth origin'; Location = [Drawing.Point]::new(12, 26); AutoSize = $true }
    $authOriginBox = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(112, 22); Size = [Drawing.Size]::new(718, 23); Anchor = 'Top,Left,Right' }
    $cookieLabel = [Windows.Forms.Label]@{ Text = 'Cookie'; Location = [Drawing.Point]::new(12, 58); AutoSize = $true }
    $cookieBox = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(112, 54); Size = [Drawing.Size]::new(718, 23); Anchor = 'Top,Left,Right' }
    $authLabel = [Windows.Forms.Label]@{ Text = 'Authorization'; Location = [Drawing.Point]::new(12, 90); AutoSize = $true }
    $authBox = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(112, 86); Size = [Drawing.Size]::new(650, 23); Anchor = 'Top,Left,Right' }
    $hideAuthCheckBox = [Windows.Forms.CheckBox]@{ Text = 'Hide'; Location = [Drawing.Point]::new(772, 88); AutoSize = $true; Anchor = 'Top,Right' }
    $refererLabel = [Windows.Forms.Label]@{ Text = 'Referer'; Location = [Drawing.Point]::new(12, 122); AutoSize = $true }
    $refererBox = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(112, 118); Size = [Drawing.Size]::new(718, 23); Anchor = 'Top,Left,Right' }
    $extraHeadersLabel = [Windows.Forms.Label]@{ Text = 'Extra headers'; Location = [Drawing.Point]::new(12, 154); AutoSize = $true }
    $extraHeadersHint = [Windows.Forms.Label]@{ Text = '(Name: Value)'; Location = [Drawing.Point]::new(12, 172); AutoSize = $true; ForeColor = [Drawing.SystemColors]::GrayText }
    $extraHeadersBox = [Windows.Forms.TextBox]@{
        Location = [Drawing.Point]::new(112, 150); Size = [Drawing.Size]::new(718, 56)
        Multiline = $true; ScrollBars = 'Vertical'; Anchor = 'Top,Left,Right'
    }
    $authGroupBox.Controls.AddRange(@(
        $authOriginLabel, $authOriginBox,
        $cookieLabel, $cookieBox,
        $authLabel, $authBox, $hideAuthCheckBox,
        $refererLabel, $refererBox,
        $extraHeadersLabel, $extraHeadersHint, $extraHeadersBox
    ))

    $bottomPanel = [Windows.Forms.Panel]@{
        Location = [Drawing.Point]::new(0, $authGroupBoxTop); Size = [Drawing.Size]::new(880, 278)
        Anchor = 'Top,Bottom,Left,Right'
    }
    $folderLabel = [Windows.Forms.Label]@{ Text = 'Save images to'; Location = [Drawing.Point]::new(18, 6); AutoSize = $true }
    $folderBox = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(18, 30); Size = [Drawing.Size]::new(738, 25); Anchor = 'Top,Left,Right' }
    $browseButton = [Windows.Forms.Button]@{ Text = 'Browse...'; Location = [Drawing.Point]::new(766, 27); Size = [Drawing.Size]::new(96, 30); Anchor = 'Top,Right' }
    $downloadButton = [Windows.Forms.Button]@{ Text = 'Download Images'; Location = [Drawing.Point]::new(18, 72); Size = [Drawing.Size]::new(150, 34) }
    $progress = [Windows.Forms.ProgressBar]@{ Location = [Drawing.Point]::new(184, 77); Size = [Drawing.Size]::new(678, 23); Anchor = 'Top,Left,Right' }
    $status = [Windows.Forms.Label]@{ Text = 'Ready'; Location = [Drawing.Point]::new(18, 118); AutoSize = $true }
    $resultsBox = [Windows.Forms.TextBox]@{
        Location = [Drawing.Point]::new(18, 144); Size = [Drawing.Size]::new(844, 116)
        Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; Anchor = 'Top,Bottom,Left,Right'
    }
    $bottomPanel.Controls.AddRange(@($folderLabel, $folderBox, $browseButton, $downloadButton, $progress, $status, $resultsBox))

    $form.Controls.AddRange(@(
        $namesLabel, $urlsLabel, $hintLabel, $namesBox, $urlsBox,
        $authToggleButton, $clearAuthButton, $authActiveLabel,
        $authGroupBox, $bottomPanel
    ))

    $updateAuthIndicators = {
        $hasAuth = (-not [string]::IsNullOrWhiteSpace($authOriginBox.Text)) -or
            (-not [string]::IsNullOrWhiteSpace($cookieBox.Text)) -or
            (-not [string]::IsNullOrWhiteSpace($authBox.Text)) -or
            (-not [string]::IsNullOrWhiteSpace($refererBox.Text)) -or
            (-not [string]::IsNullOrWhiteSpace($extraHeadersBox.Text))
        $clearAuthButton.Enabled = $hasAuth -and $downloadButton.Enabled
        $authActiveLabel.Text = if ($hasAuth) { 'Custom auth/headers active' } else { '' }
        $prefix = if ($state.AuthExpanded) { '[-] ' } else { '[+] ' }
        $authToggleButton.Text = $prefix + 'Auth && Headers (Cookie, Authorization, Referer...)'
    }

    $updateBottomPanelLayout = {
        if ($state.AdjustingLayout) { return }
        $state.AdjustingLayout = $true
        $form.SuspendLayout()
        try {
            $unScrolledBottomTop = if ($state.AuthExpanded) { $authGroupBoxTop + $authSectionHeight + 8 } else { $authGroupBoxTop }
            $remainingHeight = $form.ClientSize.Height - $unScrolledBottomTop
            if ($remainingHeight -lt $minimumBottomPanelHeight) {
                $bottomPanel.Anchor = 'Top,Left,Right'
                $bottomPanel.Top = $unScrolledBottomTop + $form.AutoScrollPosition.Y
                $bottomPanel.Height = $minimumBottomPanelHeight
                if (-not $form.AutoScroll) { $form.AutoScroll = $true }
            } else {
                if ($form.AutoScroll) {
                    $form.AutoScrollPosition = [Drawing.Point]::Empty
                    $form.AutoScroll = $false
                }
                $bottomPanel.Anchor = 'Top,Bottom,Left,Right'
                $bottomPanel.Top = $unScrolledBottomTop
                $bottomPanel.Height = $remainingHeight
            }
        } finally {
            $form.ResumeLayout($true)
            $state.AdjustingLayout = $false
        }
    }

    $authOriginBox.Add_TextChanged($updateAuthIndicators)
    $cookieBox.Add_TextChanged($updateAuthIndicators)
    $authBox.Add_TextChanged($updateAuthIndicators)
    $refererBox.Add_TextChanged($updateAuthIndicators)
    $extraHeadersBox.Add_TextChanged($updateAuthIndicators)

    $hideAuthCheckBox.Add_CheckedChanged({
        $authBox.UseSystemPasswordChar = $hideAuthCheckBox.Checked
    })

    $clearAuthButton.Add_Click({
        $authOriginBox.Clear()
        $cookieBox.Clear()
        $authBox.Clear()
        $refererBox.Clear()
        $extraHeadersBox.Clear()
        & $updateAuthIndicators
    })

    $form.Add_Resize({
        if ($form.WindowState -eq [Windows.Forms.FormWindowState]::Minimized) { return }
        & $updateBottomPanelLayout
    })

    $authToggleButton.Add_Click({
        $workArea = [Windows.Forms.Screen]::FromControl($form).WorkingArea
        $state.AdjustingLayout = $true
        $form.SuspendLayout()
        try {
            $state.AuthExpanded = -not $state.AuthExpanded
            if ($state.AuthExpanded) {
                $form.AutoScroll = $false
                $form.AutoScrollPosition = [Drawing.Point]::Empty
                $state.CollapsedHeight = $form.Height
                $state.CollapsedTop = $form.Top
                $state.HasSavedBounds = $true

                $targetHeight = [Math]::Min($form.Height + $authSectionSpacing, $workArea.Height)
                $form.MinimumSize = [Drawing.Size]::new($form.MinimumSize.Width, [Math]::Min($collapsedMinimumHeight, $workArea.Height))

                if ($form.WindowState -eq [Windows.Forms.FormWindowState]::Normal) {
                    $form.Height = $targetHeight
                    if ($form.Bottom -gt $workArea.Bottom) {
                        $form.Top = [Math]::Max($workArea.Top, $workArea.Bottom - $form.Height)
                    }
                    if ($form.Top -lt $workArea.Top) {
                        $form.Top = $workArea.Top
                    }
                }

                $authGroupBox.Visible = $true
            } else {
                $form.AutoScroll = $false
                $form.AutoScrollPosition = [Drawing.Point]::Empty
                $authGroupBox.Visible = $false
                $form.MinimumSize = [Drawing.Size]::new($form.MinimumSize.Width, [Math]::Min($collapsedMinimumHeight, $workArea.Height))

                if ($form.WindowState -eq [Windows.Forms.FormWindowState]::Normal) {
                    $restoredHeight = if ($state.HasSavedBounds) { $state.CollapsedHeight } else { [Math]::Max($form.MinimumSize.Height, $form.Height - $authSectionSpacing) }
                    $form.Height = [Math]::Max($form.MinimumSize.Height, [Math]::Min($restoredHeight, $workArea.Height))
                    if ($state.HasSavedBounds) {
                        $maxTop = [Math]::Max($workArea.Top, $workArea.Bottom - $form.Height)
                        $form.Top = [Math]::Max($workArea.Top, [Math]::Min($state.CollapsedTop, $maxTop))
                    }
                }

                $state.HasSavedBounds = $false
            }
            & $updateAuthIndicators
        } finally {
            $form.ResumeLayout($true)
            $state.AdjustingLayout = $false
        }
        & $updateBottomPanelLayout
    })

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
        try {
            [void](Get-RequestConfig -TrustedOriginText $authOriginBox.Text -CookieHeader $cookieBox.Text -AuthorizationHeader $authBox.Text -RefererHeader $refererBox.Text -ExtraHeaderLines @($extraHeadersBox.Text))
        } catch {
            [Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Invalid request header', 'OK', 'Warning') | Out-Null
            return
        }
        $downloadButton.Enabled = $false
        $browseButton.Enabled = $false
        $clearAuthButton.Enabled = $false
        $resultsBox.Clear()
        $progress.Value = 0
        $progress.Maximum = $imageUrls.Count
        try {
            $results = Invoke-ImageDownloads `
                -ImageUrls $imageUrls `
                -PreferredNames $preferredNames `
                -DestinationFolder $folderBox.Text `
                -TrustedOriginText $authOriginBox.Text `
                -CookieHeader $cookieBox.Text `
                -AuthorizationHeader $authBox.Text `
                -RefererHeader $refererBox.Text `
                -ExtraHeaderLines @($extraHeadersBox.Text) `
                -OnProgress {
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
            & $updateAuthIndicators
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
    Invoke-ImageDownloads `
        -ImageUrls $imageUrls `
        -PreferredNames $Names `
        -DestinationFolder $OutputFolder `
        -TrustedOriginText $AuthOrigin `
        -CookieHeader $Cookie `
        -AuthorizationHeader $Authorization `
        -RefererHeader $Referer `
        -ExtraHeaderLines $Headers `
        -OnProgress {
            param($current, $total, $message)
            Write-Host $message
        }
} else { Start-Gui }
