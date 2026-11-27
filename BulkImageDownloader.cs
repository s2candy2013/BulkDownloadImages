using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace BulkImageDownloader
{
    internal static class Program
    {
        [STAThread]
        private static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm());
        }
    }

    internal sealed class DownloadResult
    {
        public string Url { get; set; }
        public bool Success { get; set; }
        public string Message { get; set; }
    }

    public sealed class RequestAuthOptions
    {
        public string AuthOrigin { get; set; }
        public string Cookie { get; set; }
        public string Authorization { get; set; }
        public string Referer { get; set; }
        public string ExtraHeadersText { get; set; }
    }

    public sealed class TrustedCookieEntry
    {
        public string Name { get; set; }
        public string Value { get; set; }
        public string Domain { get; set; }
        public bool HostOnly { get; set; }
        public string Path { get; set; }
        public bool Secure { get; set; }
        public DateTimeOffset? ExpiresAt { get; set; }
        public bool Expired { get; set; }
    }

    public sealed class DownloadedPayload
    {
        public byte[] Bytes { get; set; }
        public string ContentType { get; set; }
        public Uri FinalUri { get; set; }
    }

    public sealed class CompiledRequestConfig
    {
        public Uri TrustedOrigin { get; set; }
        public Dictionary<string, string> GeneralHeaders { get; set; }
        public Dictionary<string, string> CredentialHeaders { get; set; }
        public string Referer { get; set; }
        public Dictionary<string, List<TrustedCookieEntry>> OriginSessionCookies { get; set; }
        public bool HasCredentialHeaders { get { return CredentialHeaders != null && CredentialHeaders.Count > 0; } }
    }

    public static class RequestHeaderHelper
    {
        private static readonly Regex ValidHeaderNameRegex = new Regex(@"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$", RegexOptions.Compiled);
        private static readonly HashSet<string> GeneralHeaderNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "User-Agent",
            "Accept",
            "Accept-Language"
        };
        private const string DefaultUserAgent = "BulkImageDownloader/1.0";
        private const int MaxRedirects = 10;

        public static string NormalizeSingleLineHeader(string rawValue, string expectedHeaderName)
        {
            if (string.IsNullOrWhiteSpace(rawValue))
            {
                return string.Empty;
            }

            var normalized = rawValue.Replace("\r", string.Empty).Replace("\n", string.Empty).Trim();
            if (!string.IsNullOrEmpty(expectedHeaderName))
            {
                var prefix = expectedHeaderName + ":";
                if (normalized.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                {
                    normalized = normalized.Substring(prefix.Length).Trim();
                }
            }
            return normalized;
        }

        public static Uri ParseTrustedHttpsOrigin(string rawOrigin)
        {
            var normalized = NormalizeSingleLineHeader(rawOrigin, null);
            if (string.IsNullOrEmpty(normalized))
            {
                return null;
            }

            Uri uri;
            if (!Uri.TryCreate(normalized, UriKind.Absolute, out uri))
            {
                throw new ArgumentException("Invalid Auth origin (expected an HTTPS origin such as 'https://example.com'): " + normalized);
            }
            if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                throw new ArgumentException("Auth origin must use https:// so credentials are not sent in cleartext: " + normalized);
            }
            if (string.IsNullOrWhiteSpace(uri.Host))
            {
                throw new ArgumentException("Auth origin must include a host name: " + normalized);
            }

            var builder = new UriBuilder(Uri.UriSchemeHttps, uri.Host, uri.IsDefaultPort ? -1 : uri.Port);
            return builder.Uri;
        }

        public static string GetCanonicalHost(string host)
        {
            if (string.IsNullOrWhiteSpace(host))
            {
                return string.Empty;
            }
            var trimmed = host.Trim();
            try
            {
                var idn = new IdnMapping();
                return idn.GetAscii(trimmed).ToLowerInvariant();
            }
            catch
            {
                return trimmed.ToLowerInvariant();
            }
        }

        public static string GetCanonicalOriginKey(Uri uri)
        {
            if (uri == null)
            {
                return string.Empty;
            }
            return string.Format(
                CultureInfo.InvariantCulture,
                "{0}://{1}:{2}",
                uri.Scheme.ToLowerInvariant(),
                GetCanonicalHost(uri.Host),
                uri.Port);
        }

        public static bool IsSameOrigin(Uri left, Uri right)
        {
            if (left == null || right == null)
            {
                return false;
            }
            return string.Equals(left.Scheme, right.Scheme, StringComparison.OrdinalIgnoreCase)
                && string.Equals(GetCanonicalHost(left.Host), GetCanonicalHost(right.Host), StringComparison.OrdinalIgnoreCase)
                && left.Port == right.Port;
        }

        public static CompiledRequestConfig CompileConfig(RequestAuthOptions options)
        {
            var allHeaders = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            var trustedOrigin = options == null ? null : ParseTrustedHttpsOrigin(options.AuthOrigin);

            if (options != null && !string.IsNullOrWhiteSpace(options.ExtraHeadersText))
            {
                var lines = options.ExtraHeadersText.Split(new[] { "\r\n", "\n", "\r" }, StringSplitOptions.None);
                foreach (var rawLine in lines)
                {
                    var line = rawLine.Trim();
                    if (string.IsNullOrEmpty(line))
                    {
                        continue;
                    }

                    var colonIndex = line.IndexOf(':');
                    if (colonIndex <= 0)
                    {
                        throw new ArgumentException("Invalid extra header line (expected 'Header-Name: value'): " + line);
                    }

                    var name = line.Substring(0, colonIndex).Trim();
                    var value = line.Substring(colonIndex + 1).Trim();
                    if (!ValidHeaderNameRegex.IsMatch(name))
                    {
                        throw new ArgumentException("Invalid HTTP header name: " + name);
                    }
                    if (string.Equals(name, "Accept-Encoding", StringComparison.OrdinalIgnoreCase))
                    {
                        throw new ArgumentException("Accept-Encoding is managed automatically (gzip, deflate); remove it from Extra headers.");
                    }
                    if (string.Equals(name, "Host", StringComparison.OrdinalIgnoreCase))
                    {
                        throw new ArgumentException("Host header cannot be overridden; specify the target host in the URL instead.");
                    }

                    allHeaders[name] = value;
                }
            }

            if (options != null)
            {
                var cookie = NormalizeSingleLineHeader(options.Cookie, "Cookie");
                if (!string.IsNullOrEmpty(cookie))
                {
                    allHeaders["Cookie"] = cookie;
                }

                var authorization = NormalizeSingleLineHeader(options.Authorization, "Authorization");
                if (!string.IsNullOrEmpty(authorization))
                {
                    allHeaders["Authorization"] = authorization;
                }

                var referer = NormalizeSingleLineHeader(options.Referer, "Referer");
                if (!string.IsNullOrEmpty(referer))
                {
                    allHeaders["Referer"] = referer;
                }
            }

            var generalHeaders = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            var credentialHeaders = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            string refererValue = null;

            foreach (var pair in allHeaders)
            {
                if (string.Equals(pair.Key, "Referer", StringComparison.OrdinalIgnoreCase))
                {
                    refererValue = pair.Value;
                }
                else if (GeneralHeaderNames.Contains(pair.Key))
                {
                    generalHeaders[pair.Key] = pair.Value;
                }
                else
                {
                    credentialHeaders[pair.Key] = pair.Value;
                }
            }

            if (credentialHeaders.Count > 0 && trustedOrigin == null)
            {
                throw new ArgumentException("Specify a trusted HTTPS Auth origin (e.g. https://example.com) when sending Cookie, Authorization, or custom headers.");
            }

            if (!generalHeaders.ContainsKey("User-Agent"))
            {
                generalHeaders["User-Agent"] = DefaultUserAgent;
            }

            var config = new CompiledRequestConfig
            {
                TrustedOrigin = trustedOrigin,
                GeneralHeaders = generalHeaders,
                CredentialHeaders = credentialHeaders,
                Referer = refererValue,
                OriginSessionCookies = new Dictionary<string, List<TrustedCookieEntry>>(StringComparer.OrdinalIgnoreCase)
            };

            using (var probeRequest = BuildRequest(trustedOrigin ?? new Uri("https://example.invalid/"), config))
            {
            }

            return config;
        }

        private static string GetSanitizedReferer(string referer, Uri targetUri, Uri trustedOrigin)
        {
            if (string.IsNullOrWhiteSpace(referer))
            {
                return null;
            }

            Uri refererUri;
            if (!Uri.TryCreate(referer, UriKind.Absolute, out refererUri)
                || (!string.Equals(refererUri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                    && !string.Equals(refererUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
            {
                return null;
            }

            var isHttpsReferer = string.Equals(refererUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
            var isHttpTarget = string.Equals(targetUri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase);
            if (isHttpsReferer && isHttpTarget)
            {
                return null;
            }

            var builder = new UriBuilder(refererUri)
            {
                UserName = string.Empty,
                Password = string.Empty,
                Fragment = string.Empty
            };
            if (refererUri.IsDefaultPort)
            {
                builder.Port = -1;
            }
            var allowFullReferer = IsSameOrigin(targetUri, refererUri)
                || (trustedOrigin != null && IsSameOrigin(targetUri, trustedOrigin));
            if (!allowFullReferer)
            {
                builder.Path = "/";
                builder.Query = string.Empty;
            }
            return builder.Uri.AbsoluteUri;
        }

        private static string GetDefaultCookiePath(Uri requestUri)
        {
            var uriPath = requestUri == null ? "/" : requestUri.AbsolutePath;
            if (string.IsNullOrEmpty(uriPath) || !uriPath.StartsWith("/", StringComparison.Ordinal))
            {
                return "/";
            }
            var lastSlash = uriPath.LastIndexOf('/');
            if (lastSlash <= 0)
            {
                return "/";
            }
            return uriPath.Substring(0, lastSlash);
        }

        private static bool CookiePathMatches(string requestPath, string cookiePath)
        {
            if (string.IsNullOrEmpty(cookiePath) || cookiePath == "/")
            {
                return true;
            }
            var path = string.IsNullOrEmpty(requestPath) ? "/" : requestPath;
            if (string.Equals(path, cookiePath, StringComparison.Ordinal))
            {
                return true;
            }
            if (cookiePath.EndsWith("/", StringComparison.Ordinal))
            {
                return path.StartsWith(cookiePath, StringComparison.Ordinal);
            }
            return path.StartsWith(cookiePath + "/", StringComparison.Ordinal);
        }

        private static string MergeCookieHeader(string manualCookieHeader, List<TrustedCookieEntry> sessionCookies, Uri targetUri)
        {
            var now = DateTimeOffset.UtcNow;
            var requestPath = targetUri == null ? "/" : targetUri.AbsolutePath;

            var activeSession = new List<TrustedCookieEntry>();
            var overriddenOrDeletedNames = new HashSet<string>(StringComparer.Ordinal);

            if (sessionCookies != null)
            {
                var isHttpsTarget = targetUri != null && string.Equals(targetUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
                foreach (var entry in sessionCookies)
                {
                    if (!CookiePathMatches(requestPath, entry.Path))
                    {
                        continue;
                    }
                    if (entry.Secure && !isHttpsTarget)
                    {
                        continue;
                    }
                    overriddenOrDeletedNames.Add(entry.Name);
                    var isExpired = entry.Expired || (entry.ExpiresAt.HasValue && entry.ExpiresAt.Value <= now);
                    if (!isExpired)
                    {
                        activeSession.Add(entry);
                    }
                }
            }

            activeSession.Sort((a, b) => b.Path.Length.CompareTo(a.Path.Length));

            var segments = new List<string>();
            if (!string.IsNullOrWhiteSpace(manualCookieHeader))
            {
                foreach (var part in manualCookieHeader.Split(';'))
                {
                    var trimmed = part.Trim();
                    if (string.IsNullOrEmpty(trimmed))
                    {
                        continue;
                    }
                    var eqIndex = trimmed.IndexOf('=');
                    if (eqIndex <= 0)
                    {
                        segments.Add(trimmed);
                        continue;
                    }
                    var name = trimmed.Substring(0, eqIndex).Trim();
                    if (overriddenOrDeletedNames.Contains(name))
                    {
                        continue;
                    }
                    segments.Add(trimmed);
                }
            }

            foreach (var entry in activeSession)
            {
                segments.Add(entry.Name + "=" + entry.Value);
            }

            return string.Join("; ", segments);
        }

        private static void RecordOriginSetCookies(HttpResponseMessage response, Uri responseUri, CompiledRequestConfig config)
        {
            if (response == null || responseUri == null || config == null || config.OriginSessionCookies == null)
            {
                return;
            }

            IEnumerable<string> setCookieValues;
            if (!response.Headers.TryGetValues("Set-Cookie", out setCookieValues))
            {
                return;
            }

            var originKey = GetCanonicalOriginKey(responseUri);
            List<TrustedCookieEntry> originJar;
            if (!config.OriginSessionCookies.TryGetValue(originKey, out originJar))
            {
                originJar = new List<TrustedCookieEntry>();
                config.OriginSessionCookies[originKey] = originJar;
            }

            var responseHost = GetCanonicalHost(responseUri.Host);
            foreach (var rawSetCookie in setCookieValues)
            {
                if (string.IsNullOrWhiteSpace(rawSetCookie))
                {
                    continue;
                }

                var parts = rawSetCookie.Split(';');
                var nameValue = parts[0].Trim();
                var eqIndex = nameValue.IndexOf('=');
                if (eqIndex <= 0)
                {
                    continue;
                }

                var name = nameValue.Substring(0, eqIndex).Trim();
                var value = nameValue.Substring(eqIndex + 1).Trim();
                if (string.IsNullOrEmpty(name))
                {
                    continue;
                }

                var domainAllowed = true;
                var hostOnly = true;
                var isSecure = false;
                var cookieDomain = responseHost;
                var cookiePath = GetDefaultCookiePath(responseUri);
                var hasMaxAge = false;
                long maxAgeSeconds = 0;
                DateTimeOffset? expiresFromAttr = null;

                for (var i = 1; i < parts.Length; i++)
                {
                    var attr = parts[i].Trim();
                    if (string.Equals(attr, "Secure", StringComparison.OrdinalIgnoreCase))
                    {
                        isSecure = true;
                        continue;
                    }
                    var attrEq = attr.IndexOf('=');
                    if (attrEq <= 0)
                    {
                        continue;
                    }
                    var attrName = attr.Substring(0, attrEq).Trim();
                    var attrVal = attr.Substring(attrEq + 1).Trim();
                    if (string.Equals(attrName, "Domain", StringComparison.OrdinalIgnoreCase))
                    {
                        var normalizedDomain = GetCanonicalHost(attrVal.TrimStart('.'));
                        domainAllowed = !string.IsNullOrEmpty(normalizedDomain)
                            && (string.Equals(responseHost, normalizedDomain, StringComparison.OrdinalIgnoreCase)
                                || responseHost.EndsWith("." + normalizedDomain, StringComparison.OrdinalIgnoreCase));
                        if (domainAllowed)
                        {
                            hostOnly = false;
                            cookieDomain = normalizedDomain;
                        }
                    }
                    else if (string.Equals(attrName, "Path", StringComparison.OrdinalIgnoreCase))
                    {
                        if (!string.IsNullOrEmpty(attrVal) && attrVal.StartsWith("/", StringComparison.Ordinal))
                        {
                            cookiePath = attrVal;
                        }
                    }
                    else if (string.Equals(attrName, "Max-Age", StringComparison.OrdinalIgnoreCase))
                    {
                        long parsedMaxAge;
                        if (long.TryParse(attrVal, NumberStyles.Integer, CultureInfo.InvariantCulture, out parsedMaxAge))
                        {
                            hasMaxAge = true;
                            maxAgeSeconds = parsedMaxAge;
                        }
                    }
                    else if (string.Equals(attrName, "Expires", StringComparison.OrdinalIgnoreCase))
                    {
                        DateTimeOffset parsedExpires;
                        if (DateTimeOffset.TryParse(attrVal, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out parsedExpires))
                        {
                            expiresFromAttr = parsedExpires;
                        }
                    }
                }

                if (!domainAllowed)
                {
                    continue;
                }

                DateTimeOffset? effectiveExpires = null;
                var expired = false;
                var now = DateTimeOffset.UtcNow;
                if (hasMaxAge)
                {
                    if (maxAgeSeconds <= 0)
                    {
                        expired = true;
                        effectiveExpires = DateTimeOffset.MinValue;
                    }
                    else
                    {
                        var maxRemainingSeconds = (long)(DateTimeOffset.MaxValue - now).TotalSeconds - 1;
                        effectiveExpires = maxAgeSeconds >= maxRemainingSeconds
                            ? DateTimeOffset.MaxValue
                            : now.AddSeconds(maxAgeSeconds);
                    }
                }
                else if (expiresFromAttr.HasValue)
                {
                    effectiveExpires = expiresFromAttr.Value;
                    if (expiresFromAttr.Value <= now)
                    {
                        expired = true;
                    }
                }

                var existing = originJar.FirstOrDefault(
                    c => string.Equals(c.Name, name, StringComparison.Ordinal)
                      && string.Equals(c.Path, cookiePath, StringComparison.Ordinal)
                      && string.Equals(c.Domain, cookieDomain, StringComparison.OrdinalIgnoreCase)
                      && c.HostOnly == hostOnly);
                if (existing != null)
                {
                    existing.Value = value;
                    existing.Secure = isSecure;
                    existing.ExpiresAt = effectiveExpires;
                    existing.Expired = expired;
                }
                else
                {
                    originJar.Add(new TrustedCookieEntry
                    {
                        Name = name,
                        Value = value,
                        Domain = cookieDomain,
                        HostOnly = hostOnly,
                        Path = cookiePath,
                        Secure = isSecure,
                        ExpiresAt = effectiveExpires,
                        Expired = expired
                    });
                }
            }
        }

        private static void ApplyHeadersToRequest(HttpRequestMessage request, CompiledRequestConfig config)
        {
            foreach (var pair in config.GeneralHeaders)
            {
                request.Headers.Remove(pair.Key);
                if (!request.Headers.TryAddWithoutValidation(pair.Key, pair.Value))
                {
                    throw new ArgumentException("Header could not be applied to GET request: " + pair.Key);
                }
            }

            var effectiveReferer = GetSanitizedReferer(config.Referer, request.RequestUri, config.TrustedOrigin);
            if (!string.IsNullOrEmpty(effectiveReferer))
            {
                request.Headers.Remove("Referer");
                if (!request.Headers.TryAddWithoutValidation("Referer", effectiveReferer))
                {
                    throw new ArgumentException("Header could not be applied to GET request: Referer");
                }
            }

            string manualCookie = null;
            if (config.TrustedOrigin != null && IsSameOrigin(request.RequestUri, config.TrustedOrigin))
            {
                foreach (var pair in config.CredentialHeaders)
                {
                    if (string.Equals(pair.Key, "Cookie", StringComparison.OrdinalIgnoreCase))
                    {
                        manualCookie = pair.Value;
                        continue;
                    }
                    request.Headers.Remove(pair.Key);
                    if (!request.Headers.TryAddWithoutValidation(pair.Key, pair.Value))
                    {
                        throw new ArgumentException("Header could not be applied to GET request: " + pair.Key);
                    }
                }
            }

            List<TrustedCookieEntry> originJar = null;
            if (config.OriginSessionCookies != null)
            {
                config.OriginSessionCookies.TryGetValue(GetCanonicalOriginKey(request.RequestUri), out originJar);
            }

            var mergedCookie = MergeCookieHeader(manualCookie, originJar, request.RequestUri);
            if (!string.IsNullOrEmpty(mergedCookie))
            {
                request.Headers.Remove("Cookie");
                if (!request.Headers.TryAddWithoutValidation("Cookie", mergedCookie))
                {
                    throw new ArgumentException("Header could not be applied to GET request: Cookie");
                }
            }
        }

        public static HttpClient CreateHttpClient(CompiledRequestConfig config)
        {
            var handler = new HttpClientHandler
            {
                AllowAutoRedirect = false,
                UseCookies = false,
                AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate
            };
            ConfigureLocalTlsIfNeeded(handler);
            return CreateHttpClient(handler);
        }

        private static void ConfigureLocalTlsIfNeeded(HttpClientHandler handler)
        {
            try
            {
                var current = ServicePointManager.SecurityProtocol;
                if (current != (SecurityProtocolType)0 && (current & SecurityProtocolType.Tls12) == 0)
                {
                    var protocols = SslProtocols.Tls12;
                    if (Enum.IsDefined(typeof(SslProtocols), "Tls13"))
                    {
                        protocols |= (SslProtocols)Enum.Parse(typeof(SslProtocols), "Tls13");
                    }
                    handler.SslProtocols = protocols;
                }
            }
            catch
            {
            }
        }

        public static HttpClient CreateHttpClient(HttpMessageHandler handler)
        {
            var client = new HttpClient(handler);
            client.Timeout = TimeSpan.FromMinutes(5);
            return client;
        }

        public static HttpRequestMessage BuildRequest(Uri targetUri, CompiledRequestConfig config)
        {
            var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
            try
            {
                if (config != null)
                {
                    ApplyHeadersToRequest(request, config);
                }
                else
                {
                    request.Headers.TryAddWithoutValidation("User-Agent", DefaultUserAgent);
                }
                return request;
            }
            catch
            {
                request.Dispose();
                throw;
            }
        }

        private static bool IsRedirectStatusCode(HttpStatusCode statusCode)
        {
            var code = (int)statusCode;
            return code == 300 || code == 301 || code == 302 || code == 303 || code == 307 || code == 308;
        }

        public static void EnsureSupportedContentEncoding(HttpResponseMessage response)
        {
            if (response == null || response.Content == null)
            {
                return;
            }
            var unsupported = response.Content.Headers.ContentEncoding
                .Where(encoding => !string.IsNullOrWhiteSpace(encoding) && !string.Equals(encoding, "identity", StringComparison.OrdinalIgnoreCase))
                .ToList();
            if (unsupported.Count > 0)
            {
                throw new InvalidOperationException("Unsupported response Content-Encoding: " + string.Join(", ", unsupported));
            }
        }

        public static async Task<DownloadedPayload> DownloadWithSafeRedirectsAsync(HttpClient client, Uri initialUri, CompiledRequestConfig config)
        {
            var timeout = client.Timeout;
            using (var cts = (timeout != Timeout.InfiniteTimeSpan && timeout > TimeSpan.Zero)
                ? new CancellationTokenSource(timeout)
                : new CancellationTokenSource())
            {
                var currentUri = initialUri;

                for (var hop = 0; hop <= MaxRedirects; hop++)
                {
                    HttpResponseMessage response;
                    using (var request = BuildRequest(currentUri, config))
                    {
                        response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cts.Token);
                    }

                    RecordOriginSetCookies(response, currentUri, config);

                    if (IsRedirectStatusCode(response.StatusCode) && response.Headers.Location != null)
                    {
                        var location = response.Headers.Location;
                        var nextUri = location.IsAbsoluteUri ? location : new Uri(currentUri, location);
                        response.Dispose();

                        if (!string.Equals(nextUri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                            && !string.Equals(nextUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
                        {
                            throw new InvalidOperationException("Blocked redirect to unsupported URI scheme: " + nextUri.Scheme);
                        }
                        if (string.Equals(currentUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
                            && string.Equals(nextUri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase))
                        {
                            throw new InvalidOperationException("Blocked insecure redirect downgrade from HTTPS to HTTP: " + nextUri);
                        }

                        currentUri = nextUri;
                        continue;
                    }

                    using (response)
                    {
                        response.EnsureSuccessStatusCode();
                        EnsureSupportedContentEncoding(response);
                        var contentType = response.Content.Headers.ContentType == null ? string.Empty : response.Content.Headers.ContentType.MediaType;
                        var bytes = await ReadContentBytesWithCancellationAsync(response, currentUri, cts.Token);
                        return new DownloadedPayload
                        {
                            Bytes = bytes,
                            ContentType = contentType,
                            FinalUri = currentUri
                        };
                    }
                }

                throw new HttpRequestException("Too many redirects while downloading " + initialUri);
            }
        }

        private static async Task<byte[]> ReadContentBytesWithCancellationAsync(HttpResponseMessage response, Uri currentUri, CancellationToken cancellationToken)
        {
            using (var stream = await response.Content.ReadAsStreamAsync())
            using (var bufferStream = new MemoryStream())
            using (cancellationToken.Register(() =>
            {
                try { stream.Dispose(); } catch { }
                try { response.Dispose(); } catch { }
            }))
            {
                var buffer = new byte[81920];
                try
                {
                    while (true)
                    {
                        cancellationToken.ThrowIfCancellationRequested();
                        var read = await stream.ReadAsync(buffer, 0, buffer.Length, cancellationToken);
                        if (read <= 0)
                        {
                            break;
                        }
                        bufferStream.Write(buffer, 0, read);
                    }
                }
                catch
                {
                    if (cancellationToken.IsCancellationRequested)
                    {
                        throw new TimeoutException("The download timed out while reading response body from " + currentUri);
                    }
                    throw;
                }
                return bufferStream.ToArray();
            }
        }
    }

    internal sealed class MainForm : Form
    {
        private const int EmSetCueBanner = 0x1501;
        private const int AuthGroupBoxTop = 312;
        private const int AuthSectionHeight = 220;
        private const int AuthSectionSpacing = 228;
        private const int MinimumBottomPanelHeight = 250;
        private const int CollapsedMinimumHeight = 520;

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, string lParam);

        private readonly TextBox namesBox;
        private readonly TextBox urlsBox;
        private readonly Button authToggleButton;
        private readonly Button clearAuthButton;
        private readonly Label authActiveLabel;
        private readonly GroupBox authGroupBox;
        private readonly TextBox authOriginBox;
        private readonly TextBox cookieBox;
        private readonly TextBox authBox;
        private readonly CheckBox hideAuthCheckBox;
        private readonly TextBox refererBox;
        private readonly TextBox extraHeadersBox;
        private readonly Panel bottomPanel;
        private readonly TextBox folderBox;
        private readonly TextBox resultsBox;
        private readonly Button browseButton;
        private readonly Button downloadButton;
        private readonly ProgressBar progressBar;
        private readonly Label statusLabel;
        private bool authExpanded;
        private bool adjustingLayout;
        private int collapsedHeightBeforeExpand;
        private int collapsedTopBeforeExpand;
        private bool hasSavedCollapsedBounds;

        public MainForm()
        {
            Text = "Bulk Image Downloader";
            ClientSize = new Size(880, 590);
            MinimumSize = new Size(720, CollapsedMinimumHeight);
            StartPosition = FormStartPosition.CenterScreen;

            try
            {
                Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            }
            catch
            {
            }

            var namesLabel = new Label { Text = "Optional filenames", Location = new Point(18, 18), AutoSize = true };
            var urlsLabel = new Label { Text = "Image URLs", Location = new Point(302, 18), AutoSize = true };
            var hintLabel = new Label
            {
                Text = "Each name line maps to the matching URL. Leave a name blank to keep the URL filename; URLs may be directly separated by http.",
                Location = new Point(18, 42),
                AutoSize = true
            };

            namesBox = new TextBox
            {
                Location = new Point(18, 66),
                Size = new Size(270, 200),
                Multiline = true,
                ScrollBars = ScrollBars.Vertical,
                Anchor = AnchorStyles.Top | AnchorStyles.Left
            };
            urlsBox = new TextBox
            {
                Location = new Point(302, 66),
                Size = new Size(560, 200),
                Multiline = true,
                ScrollBars = ScrollBars.Vertical,
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };

            authToggleButton = new Button
            {
                Text = "[+] Auth && Headers (Cookie, Authorization, Referer...)",
                Location = new Point(18, 278),
                Size = new Size(340, 26),
                TextAlign = ContentAlignment.MiddleLeft
            };
            clearAuthButton = new Button
            {
                Text = "Clear auth",
                Location = new Point(366, 278),
                Size = new Size(88, 26),
                Enabled = false
            };
            authActiveLabel = new Label
            {
                Text = string.Empty,
                Location = new Point(464, 284),
                AutoSize = true,
                ForeColor = SystemColors.GrayText
            };

            authGroupBox = new GroupBox
            {
                Text = "Request Authentication && Headers (optional)",
                Location = new Point(18, AuthGroupBoxTop),
                Size = new Size(844, AuthSectionHeight),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right,
                Visible = false
            };

            var authOriginLabel = new Label { Text = "Auth origin", Location = new Point(12, 26), AutoSize = true };
            authOriginBox = new TextBox
            {
                Location = new Point(112, 22),
                Size = new Size(718, 23),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };

            var cookieLabel = new Label { Text = "Cookie", Location = new Point(12, 58), AutoSize = true };
            cookieBox = new TextBox
            {
                Location = new Point(112, 54),
                Size = new Size(718, 23),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };

            var authLabel = new Label { Text = "Authorization", Location = new Point(12, 90), AutoSize = true };
            authBox = new TextBox
            {
                Location = new Point(112, 86),
                Size = new Size(650, 23),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            hideAuthCheckBox = new CheckBox
            {
                Text = "Hide",
                Location = new Point(772, 88),
                AutoSize = true,
                Anchor = AnchorStyles.Top | AnchorStyles.Right
            };

            var refererLabel = new Label { Text = "Referer", Location = new Point(12, 122), AutoSize = true };
            refererBox = new TextBox
            {
                Location = new Point(112, 118),
                Size = new Size(718, 23),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };

            var extraHeadersLabel = new Label { Text = "Extra headers", Location = new Point(12, 154), AutoSize = true };
            var extraHeadersHint = new Label
            {
                Text = "(Name: Value)",
                Location = new Point(12, 172),
                AutoSize = true,
                ForeColor = SystemColors.GrayText
            };
            extraHeadersBox = new TextBox
            {
                Location = new Point(112, 150),
                Size = new Size(718, 56),
                Multiline = true,
                ScrollBars = ScrollBars.Vertical,
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };

            authGroupBox.Controls.AddRange(new Control[]
            {
                authOriginLabel, authOriginBox,
                cookieLabel, cookieBox,
                authLabel, authBox, hideAuthCheckBox,
                refererLabel, refererBox,
                extraHeadersLabel, extraHeadersHint, extraHeadersBox
            });

            bottomPanel = new Panel
            {
                Location = new Point(0, AuthGroupBoxTop),
                Size = new Size(880, 278),
                Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right
            };

            var folderLabel = new Label { Text = "Save images to", Location = new Point(18, 6), AutoSize = true };
            folderBox = new TextBox
            {
                Location = new Point(18, 30),
                Size = new Size(738, 25),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            browseButton = new Button
            {
                Text = "Browse...",
                Location = new Point(766, 27),
                Size = new Size(96, 30),
                Anchor = AnchorStyles.Top | AnchorStyles.Right
            };
            downloadButton = new Button { Text = "Download Images", Location = new Point(18, 72), Size = new Size(150, 34) };
            progressBar = new ProgressBar
            {
                Location = new Point(184, 77),
                Size = new Size(678, 23),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            statusLabel = new Label { Text = "Ready", Location = new Point(18, 118), AutoSize = true };
            resultsBox = new TextBox
            {
                Location = new Point(18, 144),
                Size = new Size(844, 116),
                Multiline = true,
                ReadOnly = true,
                ScrollBars = ScrollBars.Vertical,
                Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right
            };

            bottomPanel.Controls.AddRange(new Control[]
            {
                folderLabel, folderBox, browseButton,
                downloadButton, progressBar, statusLabel, resultsBox
            });

            Controls.AddRange(new Control[]
            {
                namesLabel, urlsLabel, hintLabel, namesBox, urlsBox,
                authToggleButton, clearAuthButton, authActiveLabel,
                authGroupBox, bottomPanel
            });

            AttachCueBanner(authOriginBox, "e.g. https://example.com (required for Cookie, Auth, or custom headers)");
            AttachCueBanner(cookieBox, "e.g. session=abc123; token=xyz");
            AttachCueBanner(authBox, "e.g. Bearer eyJhbGci... or Basic ...");
            AttachCueBanner(refererBox, "e.g. https://example.com/gallery");

            authToggleButton.Click += AuthToggleButton_Click;
            clearAuthButton.Click += ClearAuthButton_Click;
            hideAuthCheckBox.CheckedChanged += HideAuthCheckBox_CheckedChanged;
            authOriginBox.TextChanged += AuthFields_TextChanged;
            cookieBox.TextChanged += AuthFields_TextChanged;
            authBox.TextChanged += AuthFields_TextChanged;
            refererBox.TextChanged += AuthFields_TextChanged;
            extraHeadersBox.TextChanged += AuthFields_TextChanged;
            browseButton.Click += BrowseButton_Click;
            downloadButton.Click += DownloadButton_Click;
            Resize += MainForm_Resize;
        }

        private static void AttachCueBanner(TextBox textBox, string placeholder)
        {
            textBox.HandleCreated += (sender, args) => SetCueBanner(textBox, placeholder);
            if (textBox.IsHandleCreated)
            {
                SetCueBanner(textBox, placeholder);
            }
        }

        private static void SetCueBanner(TextBox textBox, string placeholder)
        {
            try
            {
                if (textBox != null && textBox.IsHandleCreated)
                {
                    SendMessage(textBox.Handle, EmSetCueBanner, (IntPtr)1, placeholder);
                }
            }
            catch
            {
            }
        }

        private bool HasAnyAuthInput()
        {
            return !string.IsNullOrWhiteSpace(authOriginBox.Text)
                || !string.IsNullOrWhiteSpace(cookieBox.Text)
                || !string.IsNullOrWhiteSpace(authBox.Text)
                || !string.IsNullOrWhiteSpace(refererBox.Text)
                || !string.IsNullOrWhiteSpace(extraHeadersBox.Text);
        }

        private void UpdateAuthStatusIndicators()
        {
            var hasAuth = HasAnyAuthInput();
            clearAuthButton.Enabled = hasAuth && downloadButton.Enabled;
            authActiveLabel.Text = hasAuth ? "Custom auth/headers active" : string.Empty;
            authToggleButton.Text = (authExpanded ? "[-] " : "[+] ") + "Auth && Headers (Cookie, Authorization, Referer...)";
        }

        private void AuthFields_TextChanged(object sender, EventArgs eventArgs)
        {
            UpdateAuthStatusIndicators();
        }

        private void HideAuthCheckBox_CheckedChanged(object sender, EventArgs eventArgs)
        {
            authBox.UseSystemPasswordChar = hideAuthCheckBox.Checked;
        }

        private void ClearAuthButton_Click(object sender, EventArgs eventArgs)
        {
            authOriginBox.Clear();
            cookieBox.Clear();
            authBox.Clear();
            refererBox.Clear();
            extraHeadersBox.Clear();
            UpdateAuthStatusIndicators();
        }

        private void MainForm_Resize(object sender, EventArgs eventArgs)
        {
            if (WindowState == FormWindowState.Minimized)
            {
                return;
            }
            UpdateBottomPanelLayout();
        }

        private void UpdateBottomPanelLayout()
        {
            if (adjustingLayout)
            {
                return;
            }
            adjustingLayout = true;
            SuspendLayout();
            try
            {
                var unScrolledBottomTop = authExpanded ? (AuthGroupBoxTop + AuthSectionHeight + 8) : AuthGroupBoxTop;
                var remainingHeight = ClientSize.Height - unScrolledBottomTop;
                if (remainingHeight < MinimumBottomPanelHeight)
                {
                    bottomPanel.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
                    bottomPanel.Top = unScrolledBottomTop + AutoScrollPosition.Y;
                    bottomPanel.Height = MinimumBottomPanelHeight;
                    if (!AutoScroll)
                    {
                        AutoScroll = true;
                    }
                }
                else
                {
                    if (AutoScroll)
                    {
                        AutoScrollPosition = Point.Empty;
                        AutoScroll = false;
                    }
                    bottomPanel.Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right;
                    bottomPanel.Top = unScrolledBottomTop;
                    bottomPanel.Height = remainingHeight;
                }
            }
            finally
            {
                ResumeLayout(true);
                adjustingLayout = false;
            }
        }

        private void AuthToggleButton_Click(object sender, EventArgs eventArgs)
        {
            var workArea = Screen.FromControl(this).WorkingArea;
            ApplyAuthExpandedState(!authExpanded, workArea);
        }

        internal void ApplyAuthExpandedState(bool expand, Rectangle workArea)
        {
            adjustingLayout = true;
            SuspendLayout();
            try
            {
                authExpanded = expand;
                if (authExpanded)
                {
                    AutoScroll = false;
                    AutoScrollPosition = Point.Empty;
                    collapsedHeightBeforeExpand = Height;
                    collapsedTopBeforeExpand = Top;
                    hasSavedCollapsedBounds = true;

                    var targetHeight = Math.Min(Height + AuthSectionSpacing, workArea.Height);
                    MinimumSize = new Size(MinimumSize.Width, Math.Min(CollapsedMinimumHeight, workArea.Height));

                    if (WindowState == FormWindowState.Normal)
                    {
                        Height = targetHeight;
                        if (Bottom > workArea.Bottom)
                        {
                            Top = Math.Max(workArea.Top, workArea.Bottom - Height);
                        }
                        if (Top < workArea.Top)
                        {
                            Top = workArea.Top;
                        }
                    }

                    authGroupBox.Visible = true;
                }
                else
                {
                    AutoScroll = false;
                    AutoScrollPosition = Point.Empty;
                    authGroupBox.Visible = false;
                    MinimumSize = new Size(MinimumSize.Width, Math.Min(CollapsedMinimumHeight, workArea.Height));

                    if (WindowState == FormWindowState.Normal)
                    {
                        var restoredHeight = hasSavedCollapsedBounds
                            ? collapsedHeightBeforeExpand
                            : Math.Max(MinimumSize.Height, Height - AuthSectionSpacing);
                        Height = Math.Max(MinimumSize.Height, Math.Min(restoredHeight, workArea.Height));
                        if (hasSavedCollapsedBounds)
                        {
                            Top = Math.Max(workArea.Top, Math.Min(collapsedTopBeforeExpand, Math.Max(workArea.Top, workArea.Bottom - Height)));
                        }
                    }

                    hasSavedCollapsedBounds = false;
                }
                UpdateAuthStatusIndicators();
            }
            finally
            {
                ResumeLayout(true);
                adjustingLayout = false;
            }
            UpdateBottomPanelLayout();
        }

        private void BrowseButton_Click(object sender, EventArgs eventArgs)
        {
            using (var dialog = new FolderBrowserDialog())
            {
                dialog.Description = "Choose where to save downloaded images";
                if (!string.IsNullOrWhiteSpace(folderBox.Text) && Directory.Exists(folderBox.Text))
                {
                    dialog.SelectedPath = folderBox.Text;
                }
                if (dialog.ShowDialog(this) == DialogResult.OK)
                {
                    folderBox.Text = dialog.SelectedPath;
                }
            }
        }

        private async void DownloadButton_Click(object sender, EventArgs eventArgs)
        {
            var urls = GetImageUrls(urlsBox.Text);
            if (urls.Count == 0)
            {
                MessageBox.Show(this, "Paste at least one valid URL starting with http or https.", "No URLs found", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            if (string.IsNullOrWhiteSpace(folderBox.Text))
            {
                MessageBox.Show(this, "Select an output folder before downloading.", "Output folder needed", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }

            var authOptions = new RequestAuthOptions
            {
                AuthOrigin = authOriginBox.Text,
                Cookie = cookieBox.Text,
                Authorization = authBox.Text,
                Referer = refererBox.Text,
                ExtraHeadersText = extraHeadersBox.Text
            };

            CompiledRequestConfig requestConfig;
            try
            {
                requestConfig = RequestHeaderHelper.CompileConfig(authOptions);
            }
            catch (Exception exception)
            {
                MessageBox.Show(this, exception.Message, "Invalid request header", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }

            downloadButton.Enabled = false;
            browseButton.Enabled = false;
            clearAuthButton.Enabled = false;
            resultsBox.Clear();
            progressBar.Minimum = 0;
            progressBar.Maximum = urls.Count;
            progressBar.Value = 0;
            var results = new List<DownloadResult>();
            var preferredNames = namesBox.Lines;

            try
            {
                Directory.CreateDirectory(folderBox.Text);
                using (var client = RequestHeaderHelper.CreateHttpClient(requestConfig))
                {
                    for (var index = 0; index < urls.Count; index++)
                    {
                        var url = urls[index];
                        statusLabel.Text = string.Format("Downloading {0} of {1}...", index + 1, urls.Count);
                        try
                        {
                            var payload = await RequestHeaderHelper.DownloadWithSafeRedirectsAsync(client, new Uri(url), requestConfig);
                            var defaultName = GetDefaultFileName(new Uri(url), payload.ContentType, index + 1);
                            var preferredName = index < preferredNames.Length ? preferredNames[index] : string.Empty;
                            var fileName = GetPreferredFileName(preferredName, defaultName);
                            var filePath = GetUniquePath(folderBox.Text, fileName);
                            File.WriteAllBytes(filePath, payload.Bytes);
                            results.Add(new DownloadResult { Url = url, Success = true, Message = "Saved " + Path.GetFileName(filePath) });
                        }
                        catch (Exception exception)
                        {
                            results.Add(new DownloadResult { Url = url, Success = false, Message = exception.Message });
                        }
                        progressBar.Value = index + 1;
                    }

                    foreach (var result in results)
                    {
                        resultsBox.AppendText(string.Format("[{0}] {1}{2}{3}{2}{2}", result.Success ? "OK" : "FAILED", result.Message, Environment.NewLine, result.Url));
                    }
                    statusLabel.Text = string.Format("Finished: {0} of {1} images downloaded.", results.Count(result => result.Success), urls.Count);
                }
            }
            catch (Exception exception)
            {
                statusLabel.Text = "Download stopped: " + exception.Message;
            }
            finally
            {
                downloadButton.Enabled = true;
                browseButton.Enabled = true;
                UpdateAuthStatusIndicators();
            }
        }

        private static List<string> GetImageUrls(string text)
        {
            var urls = new List<string>();
            var knownUrls = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (Match match in Regex.Matches(text ?? string.Empty, @"https?://.*?(?=https?://|\s|$)", RegexOptions.IgnoreCase | RegexOptions.Singleline))
            {
                var url = match.Value.TrimEnd('.', ',', ';', ')', ']', '}');
                if (knownUrls.Add(url))
                {
                    urls.Add(url);
                }
            }
            return urls;
        }

        private static string GetDefaultFileName(Uri uri, string contentType, int index)
        {
            var name = Uri.UnescapeDataString(Path.GetFileName(uri.LocalPath));
            if (string.IsNullOrWhiteSpace(name))
            {
                name = "image-" + index;
            }
            return AddSafeExtension(MakeSafeFileName(name), contentType);
        }

        private static string GetPreferredFileName(string preferredName, string fallbackName)
        {
            if (string.IsNullOrWhiteSpace(preferredName))
            {
                return fallbackName;
            }
            var name = MakeSafeFileName(Path.GetFileName(preferredName.Trim()));
            if (string.IsNullOrWhiteSpace(name))
            {
                return fallbackName;
            }
            if (!Path.HasExtension(name))
            {
                name += Path.GetExtension(fallbackName);
            }
            return name;
        }

        private static string MakeSafeFileName(string name)
        {
            foreach (var character in Path.GetInvalidFileNameChars())
            {
                name = name.Replace(character, '_');
            }
            return name;
        }

        private static string AddSafeExtension(string name, string contentType)
        {
            if (Path.HasExtension(name))
            {
                return name;
            }
            if (string.Equals(contentType, "image/png", StringComparison.OrdinalIgnoreCase)) return name + ".png";
            if (string.Equals(contentType, "image/jpeg", StringComparison.OrdinalIgnoreCase)) return name + ".jpg";
            if (string.Equals(contentType, "image/gif", StringComparison.OrdinalIgnoreCase)) return name + ".gif";
            if (string.Equals(contentType, "image/webp", StringComparison.OrdinalIgnoreCase)) return name + ".webp";
            return name + ".img";
        }

        private static string GetUniquePath(string directory, string fileName)
        {
            var candidate = Path.Combine(directory, fileName);
            if (!File.Exists(candidate))
            {
                return candidate;
            }
            var baseName = Path.GetFileNameWithoutExtension(fileName);
            var extension = Path.GetExtension(fileName);
            var number = 2;
            do
            {
                candidate = Path.Combine(directory, string.Format("{0} ({1}){2}", baseName, number, extension));
                number++;
            } while (File.Exists(candidate));
            return candidate;
        }
    }
}
