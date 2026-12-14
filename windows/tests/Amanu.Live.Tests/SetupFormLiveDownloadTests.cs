using System.IO;
using System.Reflection;
using System.Runtime.ExceptionServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Amanu.App;
using Amanu.Core.Configuration;
using Xunit;

namespace Amanu.Live.Tests;

public sealed class SetupFormLiveDownloadTests
{
    [Fact]
    public void Live_model_progress_updates_inline_bar_without_showing_local_model_bar()
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            var root = Path.Combine(Path.GetTempPath(), "amanu-setup-live-bar-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(root);
            AmanuRuntime? runtime = null;
            SetupForm? form = null;
            Window? window = null;
            try
            {
                var store = new AppSettingsStore(Path.Combine(root, "config.json"), root);
                store.Save(AppSettings.CreateConservative(root));
                runtime = (AmanuRuntime)typeof(AmanuRuntime)
                    .GetConstructors(BindingFlags.NonPublic | BindingFlags.Instance)
                    .Single()
                    .Invoke([store, store.Load(), root]);
                form = new SetupForm(runtime);
                window = new Window { Width = 760, Height = 720, Content = new ScrollViewer { Content = form.View }, ShowInTaskbar = false };
                window.Show();
                window.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);

                var localBar = (ProgressBar)typeof(SetupForm).GetField("downloadBar", BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(form)!;
                var liveBar = (ProgressBar)typeof(SetupForm).GetField("liveDownloadBar", BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(form)!;
                var liveStatus = (TextBlock)typeof(SetupForm).GetField("liveDownloadStatus", BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(form)!;
                var liveProgress = (StackPanel)typeof(SetupForm).GetField("liveProgress", BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(form)!;
                var onProgress = typeof(SetupForm).GetMethod("OnDownloadProgress", BindingFlags.NonPublic | BindingFlags.Instance)!;

                Assert.Equal(Visibility.Collapsed, liveProgress.Visibility);
                Assert.Equal(Visibility.Collapsed, liveBar.Visibility);
                Assert.Equal(Visibility.Collapsed, localBar.Visibility);

                onProgress.Invoke(form, [runtime, new DownloadProgress("Model nemotron-live", 150_000_000, 750_000_000)]);
                window.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
                window.UpdateLayout();

                Assert.Equal(Visibility.Visible, liveProgress.Visibility);
                Assert.Equal(Visibility.Visible, liveBar.Visibility);
                Assert.True(liveBar.IsVisible, "Live download bar must be effectively visible inside the live-transcript section.");
                Assert.Equal(20, liveBar.Value);
                Assert.Contains("150", liveStatus.Text);
                Assert.Contains("750", liveStatus.Text);
                Assert.Equal(Visibility.Collapsed, localBar.Visibility);
            }
            catch (Exception exception) { failure = exception; }
            finally
            {
                form?.Detach();
                window?.Close();
                runtime?.DisposeAsync().AsTask().GetAwaiter().GetResult();
                Directory.Delete(root, true);
            }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        Assert.True(thread.Join(TimeSpan.FromSeconds(30)), "Setup live download test did not finish.");
        if (failure is not null) ExceptionDispatchInfo.Capture(failure).Throw();
    }
}
