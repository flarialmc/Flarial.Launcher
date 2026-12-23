using System;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Avalonia;
using Avalonia.Collections;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Platform.Storage;
using Flarial.Launcher.Controls.SegmentedBar;
using Flarial.Launcher.Dialogs.Metadata;
using Flarial.Launcher.Management;
using Flarial.Launcher.Models;
using Flarial.Runtime.Identity;
using Flarial.Runtime.Unmanaged;
using ReactiveUI;
using ReactiveUI.Primitives;
using ReactiveUI.SourceGenerators;
using static System.Environment;
using static System.Environment.SpecialFolder;

namespace Flarial.Launcher.ViewModels;

public sealed partial class SettingsGeneralViewModel : ViewModelBase
{
    [Reactive] string? _customDllPath = null;
    [Reactive] bool _customDllSelected = false;

    [Reactive] bool _loginActive = true;
    [Reactive] bool _loginAvailable = false;
    [Reactive] bool _accountAvailable = false;

    public AvaloniaList<SegmentItem> BuildTypes { get; }
    public AccountModel Account => _mainWindowViewModel._account;

    readonly SegmentItem _customItem = new()
    {
        Title = "Custom",
        Tag = BuildType.Custom
    };

    readonly SegmentItem _releaseItem = new()
    {
        Title = "Release (v2)",
        Tag = BuildType.Release
    };

    readonly SegmentItem _betaV2Item = new()
    {
        Title = "Beta (v2)",
        IsEnabled = false,
        Tag = BuildType.BetaV2,
    };

    readonly SegmentItem _alphaV3Item = new()
    {
        Title = "Alpha (v3)",
        IsEnabled = false,
        Tag = BuildType.AlphaV3,
    };

    internal bool HasBetaAccess
    {
        get;
        set
        {
            field = value;

            var isBeta = SelectedBuild == _betaV2Item;
            var isAlpha = SelectedBuild == _alphaV3Item;
            var hasBetaAccess = isBeta || isAlpha;

            if (hasBetaAccess && !value)
                SelectedBuild = _releaseItem;

            _betaV2Item.IsEnabled = value;
            _alphaV3Item.IsEnabled = value;
        }
    }

    public SegmentItem? SelectedBuild
    {
        get;
        set
        {
            this.RaiseAndSetIfChanged(ref field, value);
            OnBuildChanged(field);
        }
    }

    public bool PerformanceMode
    {
        get;
        set
        {
            _settings.PerformanceMode = value;
            this.RaiseAndSetIfChanged(ref field, value);
        }
    }

    public bool AutomaticUpdates
    {
        get;
        set
        {
            _settings.AutomaticUpdates = value;
            this.RaiseAndSetIfChanged(ref field, value);
        }
    }

    static readonly FilePickerOpenOptions s_options = new()
    {
        FileTypeFilter = [new("Dynamic Link Libraries") { Patterns = ["*.dll"] }]
    };

    public ReactiveCommand<RxVoid, RxVoid> Open { get; }
    public ReactiveCommand<RxVoid, RxVoid> Login { get; }
    public ReactiveCommand<RxVoid, RxVoid> Logout { get; }
    public ReactiveCommand<RxVoid, RxVoid> FixXboxSignIn { get; }
    public ReactiveCommand<RxVoid, RxVoid> OpenClientV2Folder { get; }
    public ReactiveCommand<RxVoid, RxVoid> OpenClientV3Folder { get; }
    public ReactiveCommand<RxVoid, RxVoid> OpenLauncherFolder { get; }

    async Task OnOpenAsync()
    {
        var application = Application.Current!;
        var lifetime = (IClassicDesktopStyleApplicationLifetime)application.ApplicationLifetime!;
        var files = await lifetime.MainWindow!.StorageProvider.OpenFilePickerAsync(s_options);

        if (files.Any())
        {
            var path = files[0].TryGetLocalPath()!;
            CustomDllPath = _settings.CustomDllPath = path;
        }
    }

    async Task OnFixXboxSignInAsync()
    {
        if (await XboxSignInFixDialog._.ShowAsync())
            await XboxSignInFix.RunAsync();
    }

    void OnOpenLauncherFolder() => NativeMethods.ShellExecute(".");

    void OnOpenClientV2Folder()
    {
        var directory = Directory.CreateDirectory(@"..\Client");
        NativeMethods.ShellExecute(directory.FullName);
    }

    static readonly string s_alpha = Path.Combine(GetFolderPath(ApplicationData), "flarial");

    void OnOpenClientV3Folder()
    {
        var directory = Directory.CreateDirectory(s_alpha);
        NativeMethods.ShellExecute(directory.FullName);
    }

    readonly AppSettings _settings;
    readonly MainWindowViewModel _mainWindowViewModel;

    public SettingsGeneralViewModel(MainWindowViewModel mainWindowViewModel)
    {
        _mainWindowViewModel = mainWindowViewModel;
        _settings = ((App)Application.Current!).Settings;

        BuildTypes = [_releaseItem, _customItem, _betaV2Item, _alphaV3Item];

        switch (_settings.BuildType)
        {
            case BuildType.BetaV2:
                SelectedBuild = _betaV2Item;
                break;

            case BuildType.AlphaV3:
                SelectedBuild = _alphaV3Item;
                break;

            case BuildType.Release:
                SelectedBuild = _releaseItem;
                break;

            case BuildType.Custom:
                SelectedBuild = _customItem;
                CustomDllSelected = true;
                break;
        }

        CustomDllPath = _settings.CustomDllPath;
        PerformanceMode = _settings.PerformanceMode;
        AutomaticUpdates = _settings.AutomaticUpdates;

        Open = ReactiveCommand.CreateFromTask(OnOpenAsync);
        Login = ReactiveCommand.CreateFromTask(OnLoginAsync);
        Logout = ReactiveCommand.CreateFromTask(OnLogoutAsync);
        FixXboxSignIn = ReactiveCommand.CreateFromTask(OnFixXboxSignInAsync);
        OpenClientV2Folder = ReactiveCommand.Create(OnOpenClientV2Folder);
        OpenClientV3Folder = ReactiveCommand.Create(OnOpenClientV3Folder);
        OpenLauncherFolder = ReactiveCommand.Create(OnOpenLauncherFolder);
    }

    async Task OnLoginAsync()
    {
        LoginAvailable = false;

        if (!await AccountManager.AuthenticateAsync())
        {
            await OnLogoutAsync();
            return;
        }

        await LoginAsync();
    }

    internal async Task LoginAsync()
    {
        LoginAvailable = false;

        if (await AccountManager.LoginAsync() is not { } account)
        {
            await OnLogoutAsync();
            return;
        }

        HasBetaAccess = account.HasBetaAccess;
        AccountAvailable = true;

        Account.Login(account);
    }

    async Task OnLogoutAsync()
    {
        HasBetaAccess = false;
        AccountManager.Logout();

        Account.Logout();
        LoginAvailable = true;
        AccountAvailable = false;
    }

    private void OnBuildChanged(SegmentItem? item)
    {
        if (item == null) return;
        var buildType = (BuildType)item.Tag!;

        _settings.BuildType = buildType;
        CustomDllSelected = buildType is BuildType.Custom;
    }
}