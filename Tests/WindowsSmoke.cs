using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.WinForms;

// Compile against the installed assembly and drive its own WebView in a fresh profile.
class WindowsSmoke
{
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void NoUpdate();
    [DllImport("WinSparkle.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern void win_sparkle_set_did_not_find_update_callback(NoUpdate callback);
    [DllImport("WinSparkle.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern void win_sparkle_check_update_without_ui();
    private static readonly TaskCompletionSource<bool> Current = new TaskCompletionSource<bool>();
    private static readonly NoUpdate OnCurrent = () => Current.TrySetResult(true);

    [STAThread]
    static int Main(string[] args)
    {
        bool latest = Array.IndexOf(args, "--latest") >= 0;
        if (latest) win_sparkle_set_did_not_find_update_callback(OnCurrent);
        var profile = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var folder = Directory.CreateDirectory(Path.Combine(profile, "Recordings"));
        // 500 silent MPEG-1 Layer III frames at 44.1 kHz for one catalog
        // recording. This test runs independently of the live music service.
        var frame = new byte[417];
        frame[0] = 255;
        frame[1] = 251;
        frame[2] = 144;
        using (var stream = File.Create(Path.Combine(folder.FullName, "12696.mp3")))
            for (int i = 0; i < 500; i++) stream.Write(frame, 0, frame.Length);

        int result = 1;
        Application.EnableVisualStyles();
        var window = new MusicWindow(profile);
        window.Shown += async (sender, eventArgs) => {
            var view = (WebView2)window.Controls[0];
            try
            {
                await Until(view, "document.querySelector('[data-action=quick]') !== null && catalog.ids.length > 0");
                Console.WriteLine("Catalog: " + await view.ExecuteScriptAsync("[Object.keys(books).length, catalog.ids.length]"));
                await Until(view, "platformInfo?.platform === 'Windows' && platformInfo.available");
                await view.ExecuteScriptAsync("$('about').click()");
                await Until(view, "$('updates').open && !$('check').disabled && $('automatic').checked");
                await view.ExecuteScriptAsync("document.querySelector('[data-action=dismissUpdates]').click()");
                Console.WriteLine("PASS: WinSparkle accepted the key, automatic checks enabled, manual update action available");
                await view.ExecuteScriptAsync("document.querySelector('[data-action=search]').click();" +
                    "$('query').value='ylmz'; $('query').dispatchEvent(new Event('input'))");
                await Until(view, "document.querySelector('#main').textContent.includes('一粒麦子')");
                Console.WriteLine("PASS: first launch and initials search");
                await view.ExecuteScriptAsync("play(29378, false, [29378])");
                await Until(view, "active.id === 29378 && active.playing && active.duration > 10 && active.position > 0");
                await view.ExecuteScriptAsync("document.querySelector('#toggle').click()");
                await Until(view, "!active.playing && !active.error");
                Console.WriteLine("PASS: native recording cache, playback, progress and pause");
                if (latest)
                {
                    win_sparkle_check_update_without_ui();
                    if (await Task.WhenAny(Current.Task, Task.Delay(30000)) != Current.Task)
                        throw new Exception("WinSparkle did not confirm the latest GitHub version");
                    Console.WriteLine("PASS: WinSparkle read the live GitHub feed and confirmed this build is current");
                }
                result = 0;
            }
            catch (Exception e)
            {
                Console.Error.WriteLine(e);
            }
            finally { window.Close(); }
        };
        Application.Run(window);
        return result;
    }

    static async Task Until(WebView2 view, string expression)
    {
        for (int i = 0; i < 100; i++)
        {
            await Task.Delay(200);
            if (view.CoreWebView2 != null && await view.ExecuteScriptAsync(expression) == "true") return;
        }
        if (view.CoreWebView2 != null)
            Console.Error.WriteLine(await view.ExecuteScriptAsync("[location.href,document.body.innerText.slice(0,150),typeof active==='undefined'?null:active]"));
        throw new Exception("Timed out: " + expression);
    }
}
