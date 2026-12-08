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
    public async Task OrdersPagePaginatesAndConfirmsAnIdempotentCartWithinItsSession()
    {
        var completed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                var app = new Application();
                SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(Dispatcher.CurrentDispatcher));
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
                var cart = (ItemsControl)dashboard.FindName("OrderCart");
                var history = (ItemsControl)dashboard.FindName("OrderHistoryList");
                var pending = (RadioButton)dashboard.FindName("OrderFilterPending");
                var showAll = (Button)dashboard.FindName("ShowAllOrders");
                var next = (Button)dashboard.FindName("NextOrdersPage");
                var state = (ClientViewState.Locked() with { SessionId = Guid.NewGuid() }).Welcome("Kupac");
                var tea = new ClientOrderProduct(Guid.NewGuid(), "Čaj", 100m);
                var water = new ClientOrderProduct(Guid.NewGuid(), "Voda", 150m);
                var receipt = new ClientOrderReceipt(Guid.NewGuid(), 250m);
                var submitted = new List<LocalRequest>();
                var historyQueries = new List<ClientOrderHistoryQuery>();
                var initialOrder = new ClientOrderHistoryEntry(Guid.NewGuid(), ClientOrderStatus.READY,
                    DateTimeOffset.Now, 100m, [new(tea.Id, tea.Name, 1, 100m, 100m)]);
                var submitting = new TaskCompletionSource<LocalResponse>(TaskCreationOptions.RunContinuationsAsynchronously);
                TaskCompletionSource<LocalResponse>? delayedHistory = null;
                dashboard.OrderRequestAsync = request =>
                {
                    Assert.Equal(state.SessionId, request.SessionId);
                    if (request.Type == "order-products")
                        return Task.FromResult(new LocalResponse(true, null, state, OrderProducts: [tea, water]));
                    if (request.Type == "order-history")
                    {
                        var query = request.OrderHistoryQuery ?? throw new InvalidOperationException("Missing history query");
                        historyQueries.Add(query);
                        if (delayedHistory is not null) return delayedHistory.Task;
                        return Task.FromResult(new LocalResponse(true, null, state,
                            OrderHistory: new([initialOrder], query.Page, 2)));
                    }
                    Assert.Equal("order", request.Type);
                    submitted.Add(request);
                    return submitted.Count == 1 ? submitting.Task
                        : Task.FromResult(new LocalResponse(true, null, state, OrderReceipt: receipt));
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
                Assert.False(submit.IsEnabled);
                Assert.Single(history.Items);
                Assert.Equal(5, Assert.Single(historyQueries).Size);
                pending.IsChecked = true;
                Assert.Equal(new[] { ClientOrderStatus.CREATED, ClientOrderStatus.READY }, historyQueries[^1].Statuses.ToArray());
                showAll.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Assert.Equal(8, historyQueries[^1].Size);
                next.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Assert.Equal(1, historyQueries[^1].Page);

                add.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                picker.SelectedIndex = 1;
                add.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Assert.True(submit.IsEnabled);
                submit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Assert.False(submit.IsEnabled);
                submit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                var order = Assert.Single(submitted);
                Assert.Equal(250m, order.ExpectedOrderTotal);
                Assert.Equal(2, order.OrderItems!.Count);
                submitting.SetResult(new(false, null, state, OrderOutcomeUnknown: true));
                Dispatcher.CurrentDispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
                Assert.True(submit.IsEnabled);
                Assert.False(add.IsEnabled);
                submit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Assert.Equal(2, submitted.Count);
                Assert.Same(order, submitted[1]);
                Assert.Empty(cart.Items);
                Assert.False(submit.IsEnabled);
                Assert.Empty(historyQueries[^1].Statuses);
                Assert.Equal(0, historyQueries[^1].Page);
                string orderNumber = receipt.Id.ToString("D")[..8];
                Assert.Single(dashboard.Notifications, notification => notification.Message.Contains(orderNumber));

                delayedHistory = new(TaskCreationOptions.RunContinuationsAsynchronously);
                pending.IsChecked = true;
                dashboard.EndSession();
                delayedHistory.SetResult(new(true, null, state, OrderHistory: new([initialOrder], 0, 1)));
                Dispatcher.CurrentDispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
                Assert.Empty(history.Items);
                Assert.Empty(picker.Items);
                Assert.Empty(dashboard.Notifications);

                completed.SetResult();
            }
            catch (Exception ex) { completed.SetException(ex); }
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        await completed.Task.WaitAsync(TestContext.Current.CancellationToken);
    }
}
