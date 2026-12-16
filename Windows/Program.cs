using System;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

[assembly: AssemblyTitle("诗歌本 Music")]
[assembly: AssemblyVersion("0.1.2.0")]

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        bool first;
        using (var instance = new Mutex(true, @"Local\HymnalMusic", out first))
        {
            if (!first)
            {
                MessageBox.Show("诗歌本 Music 已在运行，请从任务栏打开。", "诗歌本 Music");
                return;
            }
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            Application.Run(new MusicWindow(Path.Combine(local, "HymnalMusic")));
        }
    }
}

public sealed class MusicWindow : Form
{
    private const string Home = "https://music.example/index.html";
    private readonly WebView2 view = new WebView2 { Dock = DockStyle.Fill };
    private readonly JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = 15000000 };
    private CancellationTokenSource audioRequest, scoreRequest;
    private Media media;
    private Updates updates;

    public MusicWindow(string data)
    {
        Text = "诗歌本 Music";
        Icon = Icon.ExtractAssociatedIcon(typeof(MusicWindow).Assembly.Location);
        StartPosition = FormStartPosition.CenterScreen;
        AutoScaleMode = AutoScaleMode.Dpi;
        MinimumSize = new Size(420, 500);
        ClientSize = new Size(930, Math.Min(720, Screen.PrimaryScreen.WorkingArea.Height - 70));
        Controls.Add(view);
        FormClosed += (sender, args) => {
            audioRequest?.Cancel();
            scoreRequest?.Cancel();
            updates?.Dispose();
        };
        Shown += async (sender, args) => {
            try
            {
                string folder = Path.Combine(data, "Recordings");
                media = new Media(folder);
                var environment = await CoreWebView2Environment.CreateAsync(null, Path.Combine(data, "WebData"));
                await view.EnsureCoreWebView2Async(environment);
                var core = view.CoreWebView2;
                core.Settings.AreDefaultContextMenusEnabled = false;
                core.Settings.AreDevToolsEnabled = false;
                core.Settings.IsStatusBarEnabled = false;
                core.NavigationStarting += (s, e) => e.Cancel = e.Uri != Home;
                core.NewWindowRequested += (s, e) => e.Handled = true;
                string root = Path.GetDirectoryName(typeof(MusicWindow).Assembly.Location);
                core.SetVirtualHostNameToFolderMapping("music.example", Path.Combine(root, "Web"),
                    CoreWebView2HostResourceAccessKind.Deny);
                core.SetVirtualHostNameToFolderMapping("recordings.example", folder,
                    CoreWebView2HostResourceAccessKind.DenyCors);
                core.WebMessageReceived += OnRequest;
                try { updates = new Updates(this); }
                catch (Exception error) { System.Diagnostics.Trace.WriteLine(error.Message); }
                core.Navigate(Home);
            }
            catch (Exception error)
            {
                if (IsDisposed) return;
                MessageBox.Show(this, "请检查 Microsoft Edge WebView2 运行时，或重新安装应用。\n" + error.Message, Text);
                Close();
            }
        };
    }

    private sealed class Request
    {
        public string type { get; set; }
        public int id { get; set; }
        public int serial { get; set; }
        public bool refresh { get; set; }
        public bool enabled { get; set; }
    }

    private async void OnRequest(object sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        if (args.Source != Home) return;
        var request = json.Deserialize<Request>(args.WebMessageAsJson);
        switch (request.type)
        {
            case "ready":
                view.CoreWebView2.PostWebMessageAsJson(json.Serialize(new {
                    type = "platform", platform = "Windows", version = Updates.Version,
                    enabled = updates?.Automatic ?? false, available = updates != null
                }));
                return;
            case "automatic":
                if (updates != null) updates.Automatic = request.enabled;
                return;
            case "checkUpdates":
                updates?.Check();
                return;
            case "releases":
                System.Diagnostics.Process.Start("https://github.com/subway-jack/HymnalMusic/releases/latest");
                return;
        }
        bool score = request.type == "score";
        if (!score && request.type != "audio") return;
        var previous = score ? scoreRequest : audioRequest;
        previous?.Cancel();
        if (request.id <= 0) return;
        using (var pending = new CancellationTokenSource())
        {
            if (score) scoreRequest = pending;
            else audioRequest = pending;
            string data = "";
            try
            {
                data = await Task.Run(() => media.Fetch(request.id, score, pending.Token, request.refresh));
            }
            catch (Exception) { /* Empty data lets the player show the retry action. */ }
            finally
            {
                if (audioRequest == pending) audioRequest = null;
                if (scoreRequest == pending) scoreRequest = null;
            }
            if (!pending.IsCancellationRequested && !view.IsDisposed)
                view.CoreWebView2.PostWebMessageAsJson(json.Serialize(new { request.type, request.id, request.serial, data }));
        }
    }
}
