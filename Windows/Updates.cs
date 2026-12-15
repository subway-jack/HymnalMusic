using Microsoft.Win32;
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;

internal sealed class Updates : IDisposable
{
    private const string Feed = "https://github.com/subway-jack/HymnalMusic/releases/latest/download/Windows.xml";
    private const string Settings = @"Software\HymnalMusic\Updates";
    private const string Dll = "WinSparkle.dll";
    private const CallingConvention Cdecl = CallingConvention.Cdecl;

    [UnmanagedFunctionPointer(Cdecl)]
    private delegate void Shutdown();
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern void win_sparkle_init();
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern void win_sparkle_cleanup();
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern void win_sparkle_check_update_with_ui();
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern void win_sparkle_set_registry_path(string path);
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern void win_sparkle_set_appcast_url(string url);
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern int win_sparkle_set_eddsa_public_key(string key);
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern void win_sparkle_set_update_check_interval(int seconds);
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern void win_sparkle_set_shutdown_request_callback(Shutdown handler);
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern void win_sparkle_set_automatic_check_for_updates(int enabled);
    [DllImport(Dll, CallingConvention = Cdecl)] private static extern int win_sparkle_get_automatic_check_for_updates();
    [DllImport(Dll, CallingConvention = Cdecl, CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern void win_sparkle_set_app_details(string company, string name, string version);

    // The native callback runs on the updater's worker thread. Keep its delegate
    // rooted until cleanup and let the UI thread shut the player down normally.
    private readonly Shutdown shutdown;
    internal static readonly string Version = typeof(Updates).Assembly.GetName().Version.ToString(3);

    internal Updates(Form window)
    {
        shutdown = () => {
            if (window.IsHandleCreated && !window.IsDisposed)
                window.BeginInvoke(new Action(window.Close));
        };
        using (var reader = new StreamReader(typeof(Updates).Assembly.GetManifestResourceStream("updates.key")))
            if (win_sparkle_set_eddsa_public_key(reader.ReadToEnd().Trim()) != 1)
                throw new InvalidDataException("更新签名公钥无效");
        win_sparkle_set_app_details("HymnalMusic", "诗歌本 Music", Version);
        win_sparkle_set_registry_path(Settings);
        win_sparkle_set_appcast_url(Feed);
        win_sparkle_set_shutdown_request_callback(shutdown);
        win_sparkle_set_update_check_interval(86400);
        if (Registry.GetValue(@"HKEY_CURRENT_USER\" + Settings, "CheckForUpdates", null) == null)
            Automatic = true;
        win_sparkle_init();
    }

    internal bool Automatic
    {
        get { return win_sparkle_get_automatic_check_for_updates() == 1; }
        set { win_sparkle_set_automatic_check_for_updates(value ? 1 : 0); }
    }
    internal void Check() { win_sparkle_check_update_with_ui(); }
    public void Dispose() { win_sparkle_cleanup(); }
}
