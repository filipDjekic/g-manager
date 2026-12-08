using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Threading;
using GManager.Client.Domain;
using GManager.Client.Shell.Views;
using Xunit;

namespace GManager.Client.Tests;

public sealed class DashboardOrdersTests
{
    [Fact]
    public async Task SidebarOpensProductOrderingAndSubmitsOneCart()
    {
        var completed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                var app = new Application();
                foreach (string dictionary in new[] { "ShellTheme", "GamingRoom", "DashboardTheme" })
                    app.Resources.MergedDictionaries.Add(new ResourceDictionary
                    {
                        Source = new Uri($"pack://application:,,,/GManager.Client.Shell;component/Resources/{dictionary}.xaml")
                    });
                var dashboard = new DashboardView();
                var orders = (RadioButton)dashboard.FindName("OrdersNavigation");
                var page = (ScrollViewer)dashboard.FindName("OrdersPage");
                var picker = (ComboBox)dashboard.FindName("OrderProductPicker");
                var add = (Button)dashboard.FindName("AddOrderProduct");
                var submit = (Button)dashboard.FindName("SubmitOrder");
                var state = (ClientViewState.Locked() with { SessionId = Guid.NewGuid() }).Welcome("Kupac");
                var tea = new ClientOrderProduct(Guid.NewGuid(), "Čaj", 100m);
                var water = new ClientOrderProduct(Guid.NewGuid(), "Voda", 150m);
                var receipt = new ClientOrderReceipt(Guid.NewGuid(), 250m);
                var submitted = new List<LocalRequest>();
                dashboard.OrderRequestAsync = request =>
                {
                    if (request.Type == "order-products")
                        return Task.FromResult(new LocalResponse(true, null, state, OrderProducts: [tea, water]));
                    submitted.Add(request);
                    return Task.FromResult(new LocalResponse(true, null, state, OrderReceipt: receipt));
                };
                dashboard.Measure(new Size(900, 700));
                dashboard.Arrange(new Rect(0, 0, 900, 700));
                Dispatcher.CurrentDispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);

                dashboard.UpdateSession(state, [], TimeSpan.FromMinutes(20), true, false);
                Assert.Equal("Naruči proizvode", AutomationProperties.GetName(orders));
                Assert.Equal(Visibility.Collapsed, page.Visibility);
                orders.IsChecked = true;
                Assert.Equal(Visibility.Visible, page.Visibility);
                Assert.True(orders.Focusable);
                Assert.True(add.IsEnabled);
                add.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                picker.SelectedIndex = 1;
                add.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Assert.True(submit.IsEnabled);
                submit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                var order = Assert.Single(submitted);
                Assert.Equal(250m, order.ExpectedOrderTotal);
                Assert.Equal(2, order.OrderItems!.Count);
                string orderNumber = receipt.Id.ToString("D")[..8];
                Assert.Single(dashboard.Notifications, notification => notification.Message.Contains(orderNumber));

                completed.SetResult();
            }
            catch (Exception ex) { completed.SetException(ex); }
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        await completed.Task.WaitAsync(TestContext.Current.CancellationToken);
    }
}
