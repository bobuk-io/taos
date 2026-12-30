using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;

namespace TaoWindows;

internal static class TaoDesktopNotifications
{
    /** Something was done with a notification; <see cref="TryTake"/> gives it. Raised on Windows' own thread. */
    internal static event Action? Answered;
    private static readonly Queue<TaoToastAnswer> Answers = new();
    /** A notification started this process: the window waits in the tray, and only a press on the notification itself shows it. */
    internal static bool StaysInTray => !_pressed && (_startedByButton || StartedByNotification);
    private static bool _pressed;
    private static bool _startedByButton;
    /** Windows starts the client with this argument, and what was pressed comes through NotificationInvoked. */
    internal static bool StartedByNotification { get; } =
        Environment.GetCommandLineArgs().Any(argument => argument.StartsWith("----AppNotificationActivated:", StringComparison.Ordinal));
    internal static string? Error { get; private set; }
    private static bool _registered;
    private static DateTimeOffset _lastRegistration;
    private static uint _lastDeliveryId;
    internal static string LastDelivery { get => field ?? TaoText.Get("notify_none"); private set; }
    internal static string Permission
    {
        get { try { return TaoProcessSecurity.IsElevated ? TaoText.Get("notify_admin") : PermissionWords(AppNotificationManager.Default.Setting); } catch (Exception) { return TaoText.Get("notify_unavailable"); } }
    }
    private static string PermissionWords(AppNotificationSetting setting) =>
        setting == AppNotificationSetting.Enabled ? TaoText.Get("notify_allowed") : TaoText.Get("notify_denied", setting);

    /** From a running client's own event, or the activation that started this one. */
    internal static void Receive(AppNotificationActivatedEventArgs args)
    {
        TaoToastAnswer? answer;
        try
        {
            var text = args.UserInput.TryGetValue(TaoToastAnswer.ReplyBox, out var typed) ? typed : null;
            answer = TaoToastAnswer.Parse(new Dictionary<string, string>(args.Arguments, StringComparer.Ordinal), text);
        }
        catch (Exception error) when (error is ArgumentException or System.Runtime.InteropServices.COMException) { return; }
        if (answer is null) return;
        if (answer.Action is null) _pressed = true;
        else if (Answered is null) _startedByButton = true;
        lock (Answers)
        {
            if (Answers.Count >= 16) return;
            Answers.Enqueue(answer);
        }
        Answered?.Invoke();
    }

    internal static bool TryTake([System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out TaoToastAnswer? answer)
    {
        lock (Answers) return Answers.TryDequeue(out answer);
    }

    private static void NotificationInvoked(AppNotificationManager sender, AppNotificationActivatedEventArgs args) => Receive(args);

    internal static void Register(bool force = false)
    {
        if (_registered || (!force && DateTimeOffset.UtcNow - _lastRegistration < TimeSpan.FromMinutes(1))) return;
        _lastRegistration = DateTimeOffset.UtcNow;
        try
        {
            if (TaoProcessSecurity.IsElevated)
                throw new InvalidOperationException(TaoText.Get("notify_elevated"));
            AppNotificationManager.Default.NotificationInvoked -= NotificationInvoked;
            AppNotificationManager.Default.NotificationInvoked += NotificationInvoked;
            AppNotificationManager.Default.Register("TaoS", new Uri(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico")));
            _registered = true;
            Error = null;
        }
        catch (Exception error) { Error = error.Message; }
    }

    /**
     * A message's notification. <paramref name="inFront"/>: someone is reading this account's window, so none is needed.
     * <paramref name="silent"/> puts one back in the list without showing it again.
     */
    internal static void Show(TaoToast toast, bool inFront, bool silent = false)
    {
        if (!TaoClientPreferences.Notifications) { LastDelivery = TaoText.Get("notify_off"); return; }
        if (inFront && !silent) { LastDelivery = TaoText.Get("notify_active"); return; }
        Post(toast, TaoToastRules.Tag(toast.Slot, toast.ChatId), silent);
    }

    /** What became of the person's own action (a reply that was not sent): shown whatever the chat's mute says. Its tap opens the chat. */
    internal static void ShowNotice(TaoToast toast) => Post(toast with { Actions = TaoToastActions.None }, TaoToastRules.Tag(toast.Slot, "notice:" + toast.ChatId), silent: false);

    private static void Post(TaoToast toast, string tag, bool silent)
    {
        if (!_registered) Register();
        if (!_registered) { LastDelivery = TaoText.Get("notify_no_registration"); return; }
        try
        {
            // No plaintext message or attachment paths leave the process in a desktop notification.
            var builder = new AppNotificationBuilder();
            foreach (var field in TaoToastAnswer.Arguments(toast, null)) builder.AddArgument(field.Key, field.Value);
            builder.AddText(toast.Title);
            if (!string.IsNullOrWhiteSpace(toast.Subtitle)) builder.AddText(toast.Subtitle);
            builder.AddText(toast.Body ?? TaoText.Get("group_notification_body"));
            // docs/client.md "Several accounts": whose message it is, once there is more than one account.
            if (!string.IsNullOrWhiteSpace(toast.Account)) builder.SetAttributionText(toast.Account);
            if (toast.Actions == TaoToastActions.ReplyAndRead)
            {
                builder.AddTextBox(TaoToastAnswer.ReplyBox, TaoText.Get("reply_placeholder"), "");
                builder.AddButton(Button(toast, "reply", TaoToastAnswer.Reply).SetInputId(TaoToastAnswer.ReplyBox));
            }
            if (toast.Actions != TaoToastActions.None) builder.AddButton(Button(toast, "mark_read", TaoToastAnswer.Read));
            var notification = builder.MuteAudio().BuildNotification();
            notification.Tag = tag;
            notification.Group = TaoToastRules.Group(toast.Slot);
            notification.SuppressDisplay = silent;
            AppNotificationManager.Default.Show(notification);
            _lastDeliveryId = notification.Id;
            LastDelivery = TaoText.Get("notify_submitted", notification.Id);
            _ = InspectDeliveryAsync(notification.Id);
            Error = null;
        }
        catch (Exception error) { Error = error.Message; LastDelivery = TaoText.Get("notify_failed"); }
    }

    /**
     * A ringing call: it stays on the screen until it is answered or over. No key and nothing of the invite is in it. The
     * sound is the window's (TaoNotificationSound.Ring), so that it stops with the call.
     */
    internal static void ShowCall(string slot, string chatId, string callId, string name, bool video, string? account)
    {
        if (!TaoClientPreferences.Notifications) return;
        if (!_registered) Register();
        if (!_registered) return;
        try
        {
            AppNotificationButton CallButton(string words, string action, AppNotificationButtonStyle style)
            {
                var button = new AppNotificationButton(TaoText.Get(words)).AddArgument("chat", chatId).AddArgument("slot", slot).AddArgument("call", callId).AddArgument("action", action);
                return AppNotificationButton.IsButtonStyleSupported() ? button.SetButtonStyle(style) : button;
            }
            var builder = new AppNotificationBuilder().AddArgument("chat", chatId).AddArgument("slot", slot).AddArgument("call", callId)
                .SetScenario(AppNotificationScenario.IncomingCall)
                .AddText(name)
                .AddText(TaoText.Get(video ? "incoming_video_call" : "incoming_call"));
            if (!string.IsNullOrWhiteSpace(account)) builder.SetAttributionText(account);
            builder.AddButton(CallButton("call_decline", TaoToastAnswer.Decline, AppNotificationButtonStyle.Critical));
            builder.AddButton(CallButton("call_answer", TaoToastAnswer.Answer, AppNotificationButtonStyle.Success));
            if (video) builder.AddButton(CallButton("answer_video", TaoToastAnswer.AnswerVideo, AppNotificationButtonStyle.Success));
            var notification = builder.MuteAudio().BuildNotification();
            notification.Tag = TaoToastRules.Tag(slot, "call:" + callId);
            notification.Group = TaoToastRules.Group(slot);
            notification.Expiration = DateTimeOffset.Now.AddSeconds(75); // The broker rings for a minute.
            notification.ExpiresOnReboot = true;
            AppNotificationManager.Default.Show(notification);
        }
        catch (Exception error) { Error = error.Message; }
    }

    private static AppNotificationButton Button(TaoToast toast, string words, string action)
    {
        var button = new AppNotificationButton(TaoText.Get(words));
        foreach (var field in TaoToastAnswer.Arguments(toast, action)) button.AddArgument(field.Key, field.Value);
        return button;
    }

    private static async Task InspectDeliveryAsync(uint id)
    {
        try
        {
            await Task.Delay(250);
            var delivered = await AppNotificationManager.Default.GetAllAsync();
            if (_lastDeliveryId == id) LastDelivery = TaoText.Get("notify_submitted_history", id, delivered.Count);
        }
        catch (Exception) { /* Diagnostics must never change delivery, unread state or notification history. */ }
    }

    /** Every notification of one account; the others' stay. */
    internal static async Task ClearAllAsync(string slot)
    {
        if (!_registered) return;
        try { await AppNotificationManager.Default.RemoveByGroupAsync(TaoToastRules.Group(slot)); }
        catch (Exception) { /* Account cleanup must work even when Windows notifications are unavailable. */ }
    }

    internal static async Task ClearAsync(string slot, string chatId)
    {
        if (!_registered) return;
        try
        {
            var group = TaoToastRules.Group(slot);
            await AppNotificationManager.Default.RemoveByTagAndGroupAsync(TaoToastRules.Tag(slot, chatId), group);
            if (slot == TaoToastAnswer.PrimarySlot) await AppNotificationManager.Default.RemoveByTagAndGroupAsync(chatId, group); // Older builds used the raw id.
        }
        catch (Exception) { }
    }
}
