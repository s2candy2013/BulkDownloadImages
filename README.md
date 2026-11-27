# Bulk Image Downloader

A small Windows desktop app for downloading several images at once.

## Install on Windows

Run `installer\BulkImageDownloader-Setup.exe`. The installer uses `meme.ico` for its icon and can optionally add a desktop shortcut.

## Run it

After installation, open **Bulk Image Downloader** from the Start menu or its desktop shortcut. For a portable build, run `app\BulkImageDownloader.exe` directly.

## Use it

1. Optionally paste one filename per line into **Optional filenames** (left side).
2. Paste image links into **Image URLs** (right side). Links can be one per line, separated by spaces, or pasted together as long as every new link starts with `http`.
3. Each filename maps to the URL in the same position. Leave a filename line blank to use the default filename from its URL.
4. For websites that require login, cookies, or hotlink headers, click **`[+] Auth & Headers (Cookie, Authorization, Referer...)`** and fill in:
   - **Auth origin**: required `https://` origin (e.g. `https://example.com`) whenever sending **Cookie**, **Authorization**, or custom headers. Credentials are sent **only** to this exact HTTPS origin and are stripped on other origins, `http://` links, and cross-origin redirects.
   - **Cookie**: raw cookie string (e.g. `session=abc; token=xyz`). Leading `Cookie:` is stripped automatically.
   - **Authorization**: auth header value (e.g. `Bearer eyJ...` or `Basic ...`), with an optional **Hide** toggle. Leading `Authorization:` is stripped automatically.
   - **Referer**: referring page URL (e.g. `https://example.com/gallery`). Leading `Referer:` is stripped automatically.
   - **Extra headers**: additional `Header-Name: value` lines (for example `User-Agent: Mozilla/5.0 ...` or `X-API-Key: ...`). `Accept-Encoding` is managed automatically (`gzip`, `deflate`).
5. Select a destination with **Browse...**, then click **Download Images**.

Downloaded files retain their URL filename where possible. A number is appended if a file with that name already exists.

## Command-line testing

```powershell
./BulkImageDownloader.ps1 -NoGui -OutputFolder 'C:\Temp\images' -Names 'product-shot' -Urls 'https://example.com/picture.jpg'
```

With authentication headers:

```powershell
./BulkImageDownloader.ps1 -NoGui -OutputFolder 'C:\Temp\images' `
  -Urls 'https://example.com/private.jpg' `
  -AuthOrigin 'https://example.com' `
  -Cookie 'session=abc123' `
  -Authorization 'Bearer my-token' `
  -Referer 'https://example.com/gallery' `
  -Headers 'User-Agent: Mozilla/5.0', 'X-API-Key: secret'
```
