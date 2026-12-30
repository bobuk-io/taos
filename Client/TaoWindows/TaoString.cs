using Microsoft.UI.Xaml.Markup;

namespace TaoWindows;

/** A word of TaoText in XAML: <c>Text="{local:TaoString Id=common_close}"</c>. */
[MarkupExtensionReturnType(ReturnType = typeof(string))]
public sealed partial class TaoString : MarkupExtension
{
    public string Id { get; set; } = "";

    protected override object ProvideValue() => TaoText.Get(Id);
}
