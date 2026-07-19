using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace BulkImageDownloader
{
    internal static class Program
    {
        [STAThread]
        private static void Main()
        {
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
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

    internal sealed class MainForm : Form
    {
        private readonly TextBox namesBox;
        private readonly TextBox urlsBox;
        private readonly TextBox folderBox;
        private readonly TextBox resultsBox;
        private readonly Button browseButton;
        private readonly Button downloadButton;
        private readonly ProgressBar progressBar;
        private readonly Label statusLabel;

        public MainForm()
        {
            Text = "Bulk Image Downloader";
            ClientSize = new Size(880, 580);
            MinimumSize = new Size(720, 500);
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
                Size = new Size(270, 220),
                Multiline = true,
                ScrollBars = ScrollBars.Vertical,
                Anchor = AnchorStyles.Top | AnchorStyles.Left
            };
            urlsBox = new TextBox
            {
                Location = new Point(302, 66),
                Size = new Size(560, 220),
                Multiline = true,
                ScrollBars = ScrollBars.Vertical,
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };

            var folderLabel = new Label { Text = "Save images to", Location = new Point(18, 306), AutoSize = true };
            folderBox = new TextBox
            {
                Location = new Point(18, 330),
                Size = new Size(738, 25),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            browseButton = new Button
            {
                Text = "Browse...",
                Location = new Point(766, 327),
                Size = new Size(96, 30),
                Anchor = AnchorStyles.Top | AnchorStyles.Right
            };
            downloadButton = new Button { Text = "Download Images", Location = new Point(18, 374), Size = new Size(150, 34) };
            progressBar = new ProgressBar
            {
                Location = new Point(184, 379),
                Size = new Size(678, 23),
                Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right
            };
            statusLabel = new Label { Text = "Ready", Location = new Point(18, 422), AutoSize = true };
            resultsBox = new TextBox
            {
                Location = new Point(18, 448),
                Size = new Size(844, 114),
                Multiline = true,
                ReadOnly = true,
                ScrollBars = ScrollBars.Vertical,
                Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right
            };

            Controls.AddRange(new Control[]
            {
                namesLabel, urlsLabel, hintLabel, namesBox, urlsBox, folderLabel, folderBox, browseButton,
                downloadButton, progressBar, statusLabel, resultsBox
            });

            browseButton.Click += BrowseButton_Click;
            downloadButton.Click += DownloadButton_Click;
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

            downloadButton.Enabled = false;
            browseButton.Enabled = false;
            resultsBox.Clear();
            progressBar.Minimum = 0;
            progressBar.Maximum = urls.Count;
            progressBar.Value = 0;
            var results = new List<DownloadResult>();
            var preferredNames = namesBox.Lines;

            try
            {
                Directory.CreateDirectory(folderBox.Text);
                using (var client = new HttpClient())
                {
                    client.Timeout = TimeSpan.FromMinutes(5);
                    client.DefaultRequestHeaders.UserAgent.ParseAdd("BulkImageDownloader/1.0");

                    for (var index = 0; index < urls.Count; index++)
                    {
                        var url = urls[index];
                        statusLabel.Text = string.Format("Downloading {0} of {1}...", index + 1, urls.Count);
                        try
                        {
                            using (var response = await client.GetAsync(new Uri(url)))
                            {
                                response.EnsureSuccessStatusCode();
                                var contentType = response.Content.Headers.ContentType == null ? string.Empty : response.Content.Headers.ContentType.MediaType;
                                var defaultName = GetDefaultFileName(new Uri(url), contentType, index + 1);
                                var preferredName = index < preferredNames.Length ? preferredNames[index] : string.Empty;
                                var fileName = GetPreferredFileName(preferredName, defaultName);
                                var filePath = GetUniquePath(folderBox.Text, fileName);
                                var bytes = await response.Content.ReadAsByteArrayAsync();
                                File.WriteAllBytes(filePath, bytes);
                                results.Add(new DownloadResult { Url = url, Success = true, Message = "Saved " + Path.GetFileName(filePath) });
                            }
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
