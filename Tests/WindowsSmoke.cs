using System;
using System.IO;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.WinForms;

// Compile against the installed assembly and drive its own WebView in a fresh profile.
class WindowsSmoke
{
    [STAThread]
    static int Main()
    {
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
        window.Shown += async (sender, args) => {
            var view = (WebView2)window.Controls[0];
            try
            {
                await Until(view, "document.querySelector('[data-action=quick]') !== null && catalog.ids.length > 0");
                Console.WriteLine("Catalog: " + await view.ExecuteScriptAsync("[Object.keys(books).length, catalog.ids.length]"));
                await view.ExecuteScriptAsync("document.querySelector('[data-action=search]').click();" +
                    "$('query').value='ylmz'; $('query').dispatchEvent(new Event('input'))");
                await Until(view, "document.querySelector('#main').textContent.includes('一粒麦子')");
                Console.WriteLine("PASS: first launch and initials search");
                await view.ExecuteScriptAsync("play(29378, false, [29378])");
                await Until(view, "active.id === 29378 && active.playing && active.duration > 10 && active.position > 0");
                await view.ExecuteScriptAsync("document.querySelector('#toggle').click()");
                await Until(view, "!active.playing && !active.error");
                Console.WriteLine("PASS: native recording cache, playback, progress and pause");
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
