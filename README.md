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
4. Select a destination with **Browse...**, then click **Download Images**.

Downloaded files retain their URL filename where possible. A number is appended if a file with that name already exists.

## Command-line testing

```powershell
./BulkImageDownloader.ps1 -NoGui -OutputFolder 'C:\Temp\images' -Names 'product-shot' -Urls 'https://example.com/picture.jpg'
```
