using System.Text.Json;

namespace TaoWindows;

/**
 * docs/client.md "Link previews", the player: YouTube's own embedded player and nothing else. The page is this client's, served
 * from memory at an address that names the app, so the player gets the `Referer` it asks for (error 153 otherwise).
 */
internal static class TaoYouTubePlayer
{
    internal const string Origin = "https://team.oranges.tao.windows";
    internal const string Page = Origin + "/";

    /** What the player inside the page may load. */
    private static readonly string[] Hosts =
        ["youtube.com", "youtube-nocookie.com", "ytimg.com", "googlevideo.com", "google.com", "gstatic.com", "googleapis.com", "doubleclick.net", "googlesyndication.com", "ggpht.com"];

    internal static string Html(TaoYouTubeLink link) => $$"""
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}#p{position:absolute;inset:0;width:100%;height:100%}</style>
        </head><body><div id="p"></div>
        <script src="https://www.youtube.com/iframe_api"></script>
        <script>
        function onYouTubeIframeAPIReady(){
          new YT.Player('p',{host:'https://www.youtube-nocookie.com',videoId:{{JsonSerializer.Serialize(link.Id)}},
            playerVars:{playsinline:1,autoplay:1,rel:0,origin:{{JsonSerializer.Serialize(Origin)}},start:{{link.Start ?? 0}}},
            events:{onReady:function(e){e.target.playVideo()},
                    onError:function(e){window.chrome.webview.postMessage(String(e.data))} } });
        }
        </script></body></html>
        """;

    /** The video cannot be played here: private, not embeddable, or a player that does not start. */
    internal static bool IsFailure(string? message) => message is "2" or "5" or "100" or "101" or "150" or "153";

    /** A frame inside the page: the player's own hosts and blank frames. */
    internal static bool FrameMayOpen(string address)
    {
        if (address.StartsWith("about:", StringComparison.OrdinalIgnoreCase) || address.StartsWith(Page, StringComparison.Ordinal)) return true;
        if (!Uri.TryCreate(address, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps) return false;
        return Hosts.Any(host => uri.Host.Equals(host, StringComparison.OrdinalIgnoreCase) || uri.Host.EndsWith("." + host, StringComparison.OrdinalIgnoreCase));
    }
}
