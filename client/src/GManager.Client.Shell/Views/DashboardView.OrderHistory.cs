using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using GManager.Client.Domain;

namespace GManager.Client.Shell.Views;

public partial class DashboardView
{
    const int RecentOrderCount = 5;
    const int OrdersPerPage = 8;
    readonly DispatcherTimer orderHistoryTimer = new() { Interval = TimeSpan.FromSeconds(15) };
    IReadOnlyList<OrderHistoryRow> historyRows = [];
    string historyFilter = "all";
    int historyPage, historyPageCount, historyVersion;
    bool historyBusy, historyExpanded;

    async Task RefreshOrderHistory(bool showLoading = false)
    {
        if (!CanInteract || historyBusy || OrdersPage.Visibility != Visibility.Visible
            || sessionId is not Guid currentSession || OrderRequestAsync is not { } send) return;
        int generation = orderGeneration, version = historyVersion;
        historyBusy = true;
        if (showLoading && historyRows.Count == 0)
        {
            SetOrderMessage(OrderHistoryMessage, "Učitavanje narudžbina…");
            RetryOrderHistory.Visibility = Visibility.Collapsed;
        }
        var query = new ClientOrderHistoryQuery(historyPage, historyExpanded ? OrdersPerPage : RecentOrderCount,
            historyFilter switch
            {
                "pending" => [ClientOrderStatus.CREATED, ClientOrderStatus.READY],
                "preparing" => [ClientOrderStatus.IN_PROGRESS],
                "completed" => [ClientOrderStatus.COMPLETED],
                "cancelled" => [ClientOrderStatus.CANCELLED],
                _ => []
            });
        try
        {
            var response = await send(new("order-history", Guid.NewGuid().ToString("D"), SessionId: currentSession,
                OrderHistoryQuery: query));
            if (orderGeneration != generation || historyVersion != version) return;
            if (!response.Success || response.OrderHistory is not { } result)
            {
                ShowOrderHistoryError(response.Error);
                return;
            }

            historyPageCount = result.TotalPages;
            int lastPage = Math.Max(0, historyPageCount - 1);
            if (historyPage > lastPage && historyPageCount > 0)
            {
                historyPage = lastPage;
                historyVersion++;
                return;
            }
            historyPage = Math.Min(historyPage, lastPage);
            if (!MatchesOrderHistory(result.Content))
            {
                var expandedIds = historyRows.Where(row => row.IsExpanded).Select(row => row.Entry.Id).ToHashSet();
                historyRows = result.Content.Select(entry => new OrderHistoryRow(entry)
                    { IsExpanded = expandedIds.Contains(entry.Id) }).ToArray();
                OrderHistoryList.ItemsSource = historyRows;
            }
            SetOrderMessage(OrderHistoryMessage, historyRows.Count > 0 ? "" : historyFilter == "all"
                ? "Još nemaš narudžbina." : "Nema narudžbina za izabrani status.");
            RetryOrderHistory.Visibility = Visibility.Collapsed;
            UpdateOrderHistoryNavigation();
        }
        catch (Exception ex) when (IsOrderRequestFailure(ex))
        {
            if (orderGeneration == generation && historyVersion == version) ShowOrderHistoryError();
        }
        finally
        {
            if (orderGeneration == generation)
            {
                historyBusy = false;
                if (historyVersion != version) _ = RefreshOrderHistory(showLoading: true);
            }
        }
    }

    bool MatchesOrderHistory(IReadOnlyList<ClientOrderHistoryEntry> entries) => historyRows.Count == entries.Count
        && historyRows.Zip(entries).All(pair => pair.First.Matches(pair.Second));

    void ShowOrderHistoryError(string? message = null)
    {
        SetOrderMessage(OrderHistoryMessage, message ?? "Narudžbine trenutno nisu dostupne.", "Danger");
        RetryOrderHistory.Visibility = Visibility.Visible;
    }

    async void RetryOrderHistory_Click(object sender, RoutedEventArgs e) => await RefreshOrderHistory(showLoading: true);

    void OrderFilter_Checked(object sender, RoutedEventArgs e)
    {
        if (OrderHistoryList is null || sender is not RadioButton { Tag: string filter } || historyFilter == filter) return;
        historyFilter = filter;
        historyPage = 0;
        ChangeOrderHistoryQuery();
    }

    void ShowAllOrders_Click(object sender, RoutedEventArgs e)
    {
        historyExpanded = true;
        ChangeOrderHistoryQuery();
        OrderHistoryHeading.BringIntoView();
    }

    void PreviousOrdersPage_Click(object sender, RoutedEventArgs e) => ChangeOrderHistoryPage(-1);
    void NextOrdersPage_Click(object sender, RoutedEventArgs e) => ChangeOrderHistoryPage(1);

    void ChangeOrderHistoryPage(int delta)
    {
        int next = historyPage + delta;
        if (!historyExpanded || next < 0 || next >= historyPageCount) return;
        historyPage = next;
        ChangeOrderHistoryQuery();
        OrderHistoryHeading.BringIntoView();
    }

    void ShowNewOrderInHistory()
    {
        historyPage = 0;
        historyFilter = "all";
        OrderFilterAll.IsChecked = true;
        ChangeOrderHistoryQuery();
    }

    void ChangeOrderHistoryQuery()
    {
        historyVersion++;
        ClearOrderHistoryRows();
        if (OrdersPage.Visibility == Visibility.Visible) SetOrderMessage(OrderHistoryMessage, "Učitavanje narudžbina…");
        _ = RefreshOrderHistory(showLoading: true);
    }

    void UpdateOrderHistoryNavigation()
    {
        ShowAllOrders.Visibility = !historyExpanded && historyRows.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        OrderHistoryPagination.Visibility = historyExpanded && historyPageCount > 0 ? Visibility.Visible : Visibility.Collapsed;
        OrderHistoryPageNumber.Text = $"Strana {historyPage + 1} od {historyPageCount}";
        PreviousOrdersPage.IsEnabled = historyPage > 0;
        NextOrdersPage.IsEnabled = historyPage + 1 < historyPageCount;
    }

    void ClearOrderHistoryRows()
    {
        historyRows = [];
        historyPageCount = 0;
        OrderHistoryList.ItemsSource = null;
        RetryOrderHistory.Visibility = Visibility.Collapsed;
        UpdateOrderHistoryNavigation();
    }

    void ResetOrderHistory()
    {
        orderHistoryTimer.Stop();
        historyBusy = historyExpanded = false;
        historyPage = 0;
        historyFilter = "all";
        OrderFilterAll.IsChecked = true;
        ClearOrderHistoryRows();
        SetOrderMessage(OrderHistoryMessage, "");
    }

    sealed class OrderHistoryRow(ClientOrderHistoryEntry entry)
    {
        public ClientOrderHistoryEntry Entry { get; } = entry;
        public bool Matches(ClientOrderHistoryEntry other) => Entry.Id == other.Id && Entry.Status == other.Status
            && Entry.CreatedAt == other.CreatedAt && Entry.TotalPrice == other.TotalPrice && Entry.Items.SequenceEqual(other.Items);
        public string Number => $"Narudžbina {OrderNumber(Entry.Id)}";
        public string Date => Entry.CreatedAt.ToLocalTime().ToString("dd.MM.yyyy. · HH:mm", LocalCulture);
        public string ItemCount => OrderItemCount(Entry.Items.Count);
        public string Total => OrderMoney(Entry.TotalPrice);
        public IReadOnlyList<OrderHistoryLine> Lines { get; } = entry.Items.Select(item => new OrderHistoryLine(item)).ToArray();
        public bool IsExpanded { get; set; }
        public string Status => Entry.Status switch
        {
            ClientOrderStatus.CREATED => "Primljena",
            ClientOrderStatus.IN_PROGRESS => "U pripremi",
            ClientOrderStatus.READY => "Spremna za preuzimanje",
            ClientOrderStatus.COMPLETED => "Završena",
            ClientOrderStatus.CANCELLED => "Otkazana",
            _ => "Status nije dostupan"
        };
    }

    sealed record OrderHistoryLine(ClientOrderHistoryItem Item)
    {
        public string Name => Item.ProductName ?? $"Proizvod {OrderNumber(Item.ProductId)}";
        public string QuantityAndPrice => $"{Item.Quantity} × {OrderMoney(Item.UnitPrice)}";
        public string Total => OrderMoney(Item.LineTotal);
    }
}
