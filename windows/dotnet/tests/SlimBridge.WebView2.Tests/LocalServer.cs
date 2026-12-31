using System.Net;
using System.Net.Sockets;
using System.Text;

namespace SlimBridge.WebView2.Tests;

/// <summary>
/// A minimal HTTP server for the integration tests that need a real response
/// with headers: a virtual-host folder mapping serves files as they are and
/// cannot set response headers, and <c>WebResourceRequested</c> does not fire
/// for mapped hosts (WebView2Feedback #2103), so the tests of the sandboxed
/// document handling (issue #196) serve their pages from here. It runs on a
/// background thread and serves the pages given at construction, as
/// <c>text/html</c> by default, with an optional <c>Content-Security-Policy</c> header.
/// </summary>
internal sealed class LocalServer : IDisposable
{
    private readonly HttpListener _listener = new();
    private readonly Thread _thread;
    private readonly IReadOnlyDictionary<string, Page> _pages;

    /// <summary>A page the server serves: its body, and its optional
    /// <c>Content-Security-Policy</c> header value, how long the response
    /// takes, its status, whether it is a download, the URL a redirect status
    /// points to, and its <c>Content-Type</c>.</summary>
    internal sealed record Page(
        string Body, string? ContentSecurityPolicy, int DelayMs = 0, int StatusCode = 200, bool Download = false,
        string? Location = null, string ContentType = "text/html");

    /// <summary>The server's origin, as the bridge reports it:
    /// <c>http://127.0.0.1:port</c>.</summary>
    internal string Origin { get; }

    internal LocalServer(IReadOnlyDictionary<string, Page> pages)
    {
        _pages = pages;
        int port = FreePort();
        Origin = $"http://127.0.0.1:{port}";
        _listener.Prefixes.Add($"http://127.0.0.1:{port}/");
        _listener.Start();
        _thread = new Thread(Serve) { IsBackground = true, Name = "slimbridge-test-server" };
        _thread.Start();
    }

    /// <summary>A port the OS reports as free. The brief gap before the
    /// listener binds it is not a concern in a test run.</summary>
    private static int FreePort()
    {
        TcpListener probe = new(IPAddress.Loopback, 0);
        probe.Start();
        int port = ((IPEndPoint)probe.LocalEndpoint).Port;
        probe.Stop();
        return port;
    }

    private void Serve()
    {
        while (true)
        {
            HttpListenerContext context;
            try
            {
                context = _listener.GetContext();
            }
            catch (Exception)
            {
                // The listener was closed: the run ends.
                return;
            }
            try
            {
                Respond(context);
            }
            catch (Exception)
            {
                // A failed response ends that request; the test fails on its
                // own assertion.
            }
        }
    }

    private void Respond(HttpListenerContext context)
    {
        string path = context.Request.Url?.AbsolutePath ?? "/";
        if (!_pages.TryGetValue(path, out Page? page))
        {
            context.Response.StatusCode = 404;
            context.Response.Close();
            return;
        }
        if (page.DelayMs > 0) Thread.Sleep(page.DelayMs);
        byte[] body = Encoding.UTF8.GetBytes(page.Body);
        context.Response.StatusCode = page.StatusCode;
        if (page.StatusCode == 204)
        {
            context.Response.Close();
            return;
        }
        if (page.Location is not null) context.Response.RedirectLocation = page.Location;
        if (page.Download) context.Response.Headers["Content-Disposition"] = "attachment; filename=\"test.html\"";
        context.Response.ContentType = page.ContentType;
        if (page.ContentSecurityPolicy is not null)
            context.Response.Headers["Content-Security-Policy"] = page.ContentSecurityPolicy;
        context.Response.ContentLength64 = body.Length;
        context.Response.OutputStream.Write(body, 0, body.Length);
        context.Response.Close();
    }

    public void Dispose()
    {
        _listener.Close();
        _thread.Join(TimeSpan.FromSeconds(5));
    }
}