using System;
using System.Collections.ObjectModel;
using System.Linq;
using System.Threading.Tasks;
using Byakaron.Models;
using Byakaron.Settings;
using Byakaron.Spell;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;

namespace Byakaron;

public sealed partial class MainWindow : Window
{
    private readonly ObservableCollection<SpellIssue> _issues = new();
    private readonly SpellChecker _checker = new();
    private readonly DispatcherQueue _dispatcher;
    private bool _sidebarVisible = true;
    private bool _suppressEditorSync;
    private bool _dialogShowing;

    private static readonly string SampleText =
        "আমি বাংলায় লিখি। গিয়ে দেখি নদী বয়ে চলে। হয়ে যায় সন্ধ্যা, দিয়ে রাখি বাতি। " +
        "কিছু শব্দ ভুল থাকতে পারে — সকসমসকসম আর সহমস — যা পরীক্ষক ধরবে।";

    public MainWindow()
    {
        InitializeComponent();

        _dispatcher = DispatcherQueue.GetForCurrentThread();

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        // Title bar, taskbar and Alt+Tab: an unpackaged app has no icon until it sets one.
        AppWindow.SetIcon(System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "Byakaron.ico"));
        // Caption buttons in the app's light or dark, over the Mica title bar.
        AppWindow.TitleBar.PreferredTheme = Microsoft.UI.Windowing.TitleBarTheme.UseDefaultAppMode;
        AppWindow.TitleBar.ButtonBackgroundColor = Microsoft.UI.Colors.Transparent;
        AppWindow.TitleBar.ButtonInactiveBackgroundColor = Microsoft.UI.Colors.Transparent;
        // Brushes set from code (status, chips) are redone when the theme changes.
        RootGrid.ActualThemeChanged += (_, _) =>
        {
            UpdateChrome();
            UpdateCorrectionBar();
            if (_avro is not null && _wordStart >= 0) DrawPills(_avro.State());
        };

        IssuesList.ItemsSource = _issues;
        _checker.Changed += Checker_Changed;

        _suppressEditorSync = true;
        EditorTextBox.Text = SampleText;
        _checker.Text = SampleText;
        _suppressEditorSync = false;

        SubtitleText.Text = "Loading dictionary…";
        FixAllButton.IsEnabled = false;
        UpdateChrome();

        InitAvroTyping();
        InitUpdateBar();
        _ = LoadEngineAsync();
    }

    /// <summary>"Byakaron X is ready", top right, once an update is downloaded (Updates/Updater.cs).</summary>
    private void InitUpdateBar()
    {
        var restart = new Button { Content = "Restart to update" };
        restart.Click += (_, _) => Updates.Updater.Shared.RestartAndInstall();
        var bar = new InfoBar
        {
            Title = "Update ready",
            Severity = InfoBarSeverity.Informational,
            IsClosable = true,
            IsOpen = false,
            ActionButton = restart,
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(0, 8, 16, 0),
            MaxWidth = 440,
        };
        Grid.SetRow(bar, 1);
        Canvas.SetZIndex(bar, 10);
        RootGrid.Children.Add(bar);
        Updates.Updater.Shared.StateChanged += () =>
        {
            var ready = Updates.Updater.Shared.State == Updates.UpdateState.Ready;
            if (ready) bar.Message = Updates.Updater.Shared.StatusText;
            bar.IsOpen = ready;
        };
    }

    private async Task LoadEngineAsync()
    {
        await _checker.LoadAsync();
        if (!_checker.IsReady)
        {
            SubtitleText.Text = "Dictionary unavailable";
            UpdateChrome();
        }
    }

    private void Checker_Changed(object? sender, EventArgs e)
    {
        if (!_dispatcher.HasThreadAccess)
        {
            _dispatcher.TryEnqueue(() => SyncFromChecker());
            return;
        }

        SyncFromChecker();
    }

    private void SyncFromChecker()
    {
        if (_suppressEditorSync)
        {
            // Still refresh issues/chrome after apply/ignore.
        }
        else if (!string.Equals(EditorTextBox.Text, _checker.Text, StringComparison.Ordinal))
        {
            // Cleared, or a correction rewrote the text: a word being typed
            // with Avro typing has no place in it any more.
            var selecTionStart = EditorTextBox.SelectionStart;
            var selecTionLength = EditorTextBox.SelectionLength;

            DropWord();
            _suppressEditorSync = true;
            EditorTextBox.Text = _checker.Text;

            var start = Math.Min(selecTionStart, EditorTextBox.Text.Length);
            var length = Math.Min(selecTionLength, EditorTextBox.Text.Length - start);
            EditorTextBox.Select(start, length);

            _suppressEditorSync = false;
        }

        var previousId = (IssuesList.SelectedItem as SpellIssue)?.Id;
        _issues.Clear();

        foreach (var miss in _checker.Misspellings)
        {
            _issues.Add(new SpellIssue
            {
                Id = miss.Id,
                Word = miss.Word,
                Offset = miss.Offset,
                Length = miss.Length,
                Suggestions = _checker.Suggestions(miss),
            });
        }

        if (previousId is not null)
        {
            IssuesList.SelectedItem = _issues.FirstOrDefault(i => i.Id == previousId)
                ?? _issues.FirstOrDefault();
        }
        else if (_issues.Count > 0 && IssuesList.SelectedItem is null)
        {
            IssuesList.SelectedIndex = 0;
        }

        UpdateCorrectionBar();
        UpdateChrome();
    }

    private void SidebarToggleButton_Click(object sender, RoutedEventArgs e)
    {
        _sidebarVisible = !_sidebarVisible;
        if (_sidebarVisible)
        {
            SidebarColumn.MinWidth = 220;
            SidebarColumn.MaxWidth = 340;
            SidebarColumn.Width = new GridLength(268);
            SidebarPane.Visibility = Visibility.Visible;
        }
        else
        {
            // MinWidth must drop too — otherwise the column stays ~220px empty.
            SidebarColumn.MinWidth = 0;
            SidebarColumn.MaxWidth = 0;
            SidebarColumn.Width = new GridLength(0);
            SidebarPane.Visibility = Visibility.Collapsed;
        }
    }

    private void EditorTextBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_suppressEditorSync)
        {
            return;
        }

        _checker.Text = EditorTextBox.Text ?? string.Empty;
        UpdateChrome();
    }

    private void IssuesList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        UpdateCorrectionBar();
    }

    private async void SettingsButton_Click(object sender, RoutedEventArgs e)
    {
        if (_dialogShowing) return;
        _dialogShowing = true;
        try
        {
            using var settingsPanel = new SettingsPanel();
            var dialog = new ContentDialog
            {
                XamlRoot = RootGrid.XamlRoot,
                Title = "Settings",
                CloseButtonText = "Done",
                DefaultButton = ContentDialogButton.Close,
                Content = settingsPanel,
            };
            await dialog.ShowAsync();
        }
        finally
        {
            _dialogShowing = false;
        }
    }

    private const string WebsiteUrl = "https://byakaron.com";

    private async void AboutButton_Click(object sender, RoutedEventArgs e)
    {
        if (_dialogShowing) return;
        _dialogShowing = true;
        try
        {
            var website = new HyperlinkButton { Content = "byakaron.com", Padding = new Thickness(0) };
            website.Click += async (_, _) => await Windows.System.Launcher.LaunchUriAsync(new Uri(WebsiteUrl));

            var content = new StackPanel { Spacing = 6 };
            content.Children.Add(new TextBlock { Text = "Byakaron", FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
            content.Children.Add(new TextBlock
            {
                Text = $"Version {Updates.Updater.Shared.CurrentVersion}",
                Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
            });
            content.Children.Add(new TextBlock { Text = "Developed by Nuhu Labs", Margin = new Thickness(0, 6, 0, 0) });
            content.Children.Add(website);

            var dialog = new ContentDialog
            {
                XamlRoot = RootGrid.XamlRoot,
                Title = "About Byakaron",
                CloseButtonText = "Close",
                DefaultButton = ContentDialogButton.Close,
                Content = content,
            };
            await dialog.ShowAsync();
        }
        finally
        {
            _dialogShowing = false;
        }
    }

    private async void KeyboardButton_Click(object sender, RoutedEventArgs e)
    {
        if (_dialogShowing) return;
        _dialogShowing = true;
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = RootGrid.XamlRoot,
                Title = "Byakaron keyboard",
                PrimaryButtonText = "Install keyboard",
                SecondaryButtonText = "Language settings",
                CloseButtonText = "Close",
                DefaultButton = ContentDialogButton.Primary,
                Content = new TextBlock
                {
                    Text =
                        "Adds the Byakaron Phonetic keyboard under Bangla (Bangladesh), so you can " +
                        "type Bangla in every app.\n\n" +
                        "After installing, switch to it with Win+Space or the language button on " +
                        "the taskbar, then type Bangla the way it sounds (ami → আমি).\n\n" +
                        (Keyboard.KeyboardInstaller.IsTipPresentOnDisk()
                            ? "The keyboard is installed."
                            : "Not installed yet."),
                    TextWrapping = TextWrapping.Wrap,
                },
            };

            var result = await dialog.ShowAsync();
            if (result == ContentDialogResult.Primary)
            {
                var install = await Keyboard.KeyboardInstaller.EnsureInstalledAsync();
                var done = new ContentDialog
                {
                    XamlRoot = RootGrid.XamlRoot,
                    Title = install.Success ? "Keyboard ready" : "Install failed",
                    Content = install.Message,
                    CloseButtonText = "OK",
                };
                await done.ShowAsync();
                if (install.Success)
                {
                    await Keyboard.KeyboardInstaller.OpenLanguageSettingsAsync();
                }
            }
            else if (result == ContentDialogResult.Secondary)
            {
                await Keyboard.KeyboardInstaller.OpenLanguageSettingsAsync();
            }
        }
        finally
        {
            _dialogShowing = false;
        }
    }

    private void FixAllButton_Click(object sender, RoutedEventArgs e)
    {
        if (_checker.FixAll() > 0)
        {
            // Checker_Changed syncs editor + issues.
        }
    }

    private void CopyButton_Click(object sender, RoutedEventArgs e)
    {
        var text = _checker.Text;
        if (string.IsNullOrEmpty(text))
        {
            return;
        }

        var package = new DataPackage();
        package.SetText(text);
        Clipboard.SetContent(package);
    }

    private void ClearButton_Click(object sender, RoutedEventArgs e)
    {
        _checker.Text = string.Empty;
    }

    private void IgnoreButton_Click(object sender, RoutedEventArgs e)
    {
        if (IssuesList.SelectedItem is not SpellIssue selected)
        {
            return;
        }

        var miss = _checker.Misspellings.FirstOrDefault(m => m.Id == selected.Id);
        if (miss is null)
        {
            return;
        }

        _checker.Ignore(miss);
    }

    private void SuggestionButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Content: string replacement })
        {
            return;
        }

        if (IssuesList.SelectedItem is not SpellIssue selected)
        {
            return;
        }

        var miss = _checker.Misspellings.FirstOrDefault(m => m.Id == selected.Id);
        if (miss is null)
        {
            return;
        }

        var nextOffset = miss.Offset + replacement.Length;
        _checker.Apply(replacement, miss);

        var next = _issues.FirstOrDefault(i => i.Offset >= nextOffset) ?? _issues.FirstOrDefault();
        IssuesList.SelectedItem = next;
    }

    private void UpdateCorrectionBar()
    {
        SuggestionsPanel.Children.Clear();

        if (IssuesList.SelectedItem is not SpellIssue issue)
        {
            CorrectionBar.Visibility = Visibility.Collapsed;
            return;
        }

        var miss = _checker.Misspellings.FirstOrDefault(m => m.Id == issue.Id);
        if (miss is not null && issue.Suggestions.Count == 0)
        {
            issue.Suggestions = _checker.Suggestions(miss);
        }

        CorrectionBar.Visibility = Visibility.Visible;
        CorrectionWordText.Text = issue.Word;

        if (issue.Suggestions.Count == 0)
        {
            SuggestionsPanel.Children.Add(new TextBlock
            {
                Text = "No suggestions",
                FontSize = 13,
                Foreground = ThemeBrush("AppSecondaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
            return;
        }

        foreach (var suggestion in issue.Suggestions)
        {
            var button = new Button
            {
                Content = suggestion,
                Style = (Style)Application.Current.Resources["SuggestionChipStyle"],
            };
            button.Click += SuggestionButton_Click;
            SuggestionsPanel.Children.Add(button);
        }
    }

    private void UpdateChrome()
    {
        var text = _checker.Text;
        var words = CountWords(text);
        var chars = text.Length;
        var issueCount = _issues.Count;

        WordCountText.Text = $"{words} word{(words == 1 ? string.Empty : "s")}";
        CharCountText.Text = $"{chars} character{(chars == 1 ? string.Empty : "s")}";
        IssuesHeaderText.Text = issueCount == 0 ? "Issues" : $"Issues ({issueCount})";

        if (!_checker.IsReady)
        {
            if (SubtitleText.Text is not ("Loading dictionary…" or "Dictionary unavailable"))
            {
                SubtitleText.Text = "Loading dictionary…";
            }
        }
        else if (string.IsNullOrWhiteSpace(text))
        {
            SubtitleText.Text = "বাংলা বানান পরীক্ষক";
        }
        else if (issueCount == 0)
        {
            SubtitleText.Text = $"{words} words · all clear";
        }
        else
        {
            SubtitleText.Text = $"{words} words · {issueCount} issue{(issueCount == 1 ? string.Empty : "s")}";
        }

        if (issueCount == 0)
        {
            IssuesStatusIcon.Glyph = "\uE73E";
            IssuesStatusIcon.Foreground = ThemeBrush("AppSuccessBrush");
            IssuesStatusText.Text = "No issues";
            IssuesStatusText.Foreground = ThemeBrush("AppSuccessBrush");
        }
        else
        {
            IssuesStatusIcon.Glyph = "\uE7BA";
            IssuesStatusIcon.Foreground = ThemeBrush("AppWarningBrush");
            IssuesStatusText.Text = $"{issueCount} issue{(issueCount == 1 ? string.Empty : "s")}";
            IssuesStatusText.Foreground = ThemeBrush("AppWarningBrush");
        }

        var hasText = !string.IsNullOrEmpty(text);
        FixAllButton.IsEnabled = _checker.IsReady && _issues.Count > 0;
        CopyButton.IsEnabled = hasText;
        ClearButton.IsEnabled = hasText;
    }

    /// <summary>
    /// An app brush (App.xaml) in the window's current theme. Code cannot say
    /// ThemeResource, and Application.Resources answers in the app's theme at
    /// launch, so a switch to dark while running kept the light brushes.
    /// </summary>
    private Brush ThemeBrush(string key)
    {
        var theme = new Windows.UI.ViewManagement.AccessibilitySettings().HighContrast
            ? "HighContrast"
            : RootGrid.ActualTheme == ElementTheme.Dark ? "Dark" : "Light";
        if (Application.Current.Resources.ThemeDictionaries.TryGetValue(theme, out var found) &&
            found is ResourceDictionary dict && dict.TryGetValue(key, out var brush))
        {
            return (Brush)brush;
        }
        return (Brush)Application.Current.Resources[key];
    }

    private static int CountWords(string text)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return 0;
        }

        return System.Text.RegularExpressions.Regex.Matches(text, @"[\u0980-\u09FF]+").Count;
    }
}
