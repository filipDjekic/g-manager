using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using GManager.Client.Domain;

namespace GManager.Client.Shell.Views;

public partial class DashboardView
{
    const int MaxOrderLines = 100;
    const int MaxOrderQuantity = 999;
    readonly Dictionary<Guid, int> orderQuantities = [];
    IReadOnlyList<OrderProductChoice> orderProducts = [];
    LocalRequest? pendingOrder;
    bool orderBusy;

    public Func<LocalRequest, Task<LocalResponse>>? OrderRequestAsync { get; set; }

    async void OpenOrders_Click(object sender, RoutedEventArgs e)
    {
        if (!CanInteract || sessionId is null || orderBusy) return;
        DashboardContent.IsEnabled = false;
        OrderOverlay.Visibility = Visibility.Visible;
        UpdateOrderCart();
        CloseOrders.Focus();
        if (orderProducts.Count == 0 && pendingOrder is null) await LoadOrderProducts();
    }

    async void ReloadOrderProducts_Click(object sender, RoutedEventArgs e) => await LoadOrderProducts();

    async Task LoadOrderProducts()
    {
        if (!CanInteract || orderBusy || pendingOrder is not null || sessionId is not Guid currentSession
            || OrderRequestAsync is not { } send) return;
        orderBusy = true;
        OrderStatusText.Text = "Učitavanje ponude…";
        UpdateOrderControls();
        try
        {
            var response = await send(new("order-products", Guid.NewGuid().ToString("D"), SessionId: currentSession));
            if (sessionId != currentSession) return;
            if (!response.Success || response.OrderProducts is not { } products)
            {
                OrderStatusText.Text = response.Error ?? "Ponuda trenutno nije dostupna.";
                return;
            }
            orderProducts = products.Select(product => new OrderProductChoice(product)).ToArray();
            var available = products.Select(product => product.Id).ToHashSet();
            var unavailable = orderQuantities.Keys.Where(id => !available.Contains(id)).ToArray();
            foreach (Guid id in unavailable) orderQuantities.Remove(id);
            OrderProductPicker.ItemsSource = orderProducts;
            OrderProductPicker.SelectedIndex = orderProducts.Count > 0 ? 0 : -1;
            OrderStatusText.Text = orderProducts.Count == 0 ? "Trenutno nema dostupnih proizvoda."
                : unavailable.Length > 0 ? "Nedostupni proizvodi su uklonjeni iz korpe." : "";
        }
        catch (Exception ex) when (ex is IOException or OperationCanceledException or UnauthorizedAccessException or InvalidOperationException or JsonException)
        {
            if (sessionId == currentSession) OrderStatusText.Text = "Ponudu nije moguće učitati. Pokušajte ponovo.";
        }
        finally
        {
            if (sessionId == currentSession) { orderBusy = false; UpdateOrderCart(); }
        }
    }

    async void SubmitOrder_Click(object sender, RoutedEventArgs e)
    {
        if (!CanInteract || orderBusy || orderQuantities.Count == 0 || sessionId is not Guid currentSession
            || OrderRequestAsync is not { } send) return;
        var request = pendingOrder ?? new LocalRequest("order", Guid.NewGuid().ToString("D"), SessionId: currentSession,
            OrderItems: orderQuantities.Select(item => new ClientOrderItem(item.Key, item.Value)).ToArray(),
            ExpectedOrderTotal: CartTotal());
        pendingOrder = request;
        orderBusy = true;
        OrderStatusText.Text = "Slanje narudžbine…";
        UpdateOrderControls();
        try
        {
            var response = await send(request);
            if (sessionId != currentSession) return;
            if (!response.Success || response.OrderReceipt is not { } receipt)
            {
                if (!response.Success && !response.OrderOutcomeUnknown) pendingOrder = null;
                OrderStatusText.Text = response.Error ?? "Ishod narudžbine nije potvrđen. Ponovite istu narudžbinu.";
                return;
            }
            pendingOrder = null;
            orderQuantities.Clear();
            string confirmation = $"Narudžbina #{receipt.Id.ToString("D")[..8]} je poslata. Ukupno {OrderMoney(receipt.TotalPrice)}.";
            OrderStatusText.Text = confirmation;
            Notify(confirmation);
        }
        catch (Exception ex) when (ex is IOException or OperationCanceledException or UnauthorizedAccessException or InvalidOperationException or JsonException)
        {
            if (sessionId == currentSession)
                OrderStatusText.Text = "Ishod narudžbine nije potvrđen. Ponovite istu narudžbinu.";
        }
        finally
        {
            if (sessionId == currentSession) { orderBusy = false; UpdateOrderCart(); }
        }
    }

    void OrderProductPicker_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (SubmitOrder is not null) UpdateOrderControls();
    }

    void AddOrderProduct_Click(object sender, RoutedEventArgs e)
    {
        if (OrderProductPicker.SelectedItem is OrderProductChoice choice) ChangeOrderQuantity(choice.Product.Id, 1);
    }

    void DecreaseOrderItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: Guid productId }) ChangeOrderQuantity(productId, -1);
    }

    void IncreaseOrderItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: Guid productId }) ChangeOrderQuantity(productId, 1);
    }

    void ChangeOrderQuantity(Guid productId, int delta)
    {
        if (!CanInteract || orderBusy || pendingOrder is not null) return;
        int current = orderQuantities.GetValueOrDefault(productId);
        int next = current + delta;
        if (next < 0 || next > MaxOrderQuantity || current == 0 && orderQuantities.Count >= MaxOrderLines) return;
        if (next == 0) orderQuantities.Remove(productId);
        else orderQuantities[productId] = next;
        OrderStatusText.Text = "";
        UpdateOrderCart();
    }

    void UpdateOrderCart()
    {
        var lines = orderProducts.Where(choice => orderQuantities.ContainsKey(choice.Product.Id))
            .Select(choice => new OrderCartLine(choice.Product, orderQuantities[choice.Product.Id])).ToArray();
        OrderCart.ItemsSource = lines;
        OrderTotal.Text = $"Ukupno: {OrderMoney(CartTotal())}";
        UpdateOrderControls();
    }

    decimal CartTotal() => orderProducts.Sum(choice => choice.Product.Price * orderQuantities.GetValueOrDefault(choice.Product.Id));

    void UpdateOrderControls()
    {
        bool editable = !orderBusy && pendingOrder is null;
        OrderProductPicker.IsEnabled = OrderCart.IsEnabled = ReloadOrderProducts.IsEnabled = editable;
        AddOrderProduct.IsEnabled = editable && OrderProductPicker.SelectedItem is OrderProductChoice choice
            && orderQuantities.GetValueOrDefault(choice.Product.Id) < MaxOrderQuantity
            && (orderQuantities.ContainsKey(choice.Product.Id) || orderQuantities.Count < MaxOrderLines);
        SubmitOrder.IsEnabled = !orderBusy && orderQuantities.Count > 0;
        SubmitOrder.Content = orderBusy && pendingOrder is not null ? "Slanje…"
            : pendingOrder is null ? "Potvrdi narudžbinu" : "Ponovi istu narudžbinu";
        CloseOrders.IsEnabled = !orderBusy;
    }

    void CloseOrders_Click(object sender, RoutedEventArgs e)
    {
        if (orderBusy) return;
        HideOrders();
        OpenOrders.Focus();
    }

    public void HideOrders()
    {
        if (OrderOverlay.Visibility != Visibility.Visible) return;
        OrderOverlay.Visibility = Visibility.Collapsed;
        if (LogoutOverlay.Visibility != Visibility.Visible) DashboardContent.IsEnabled = true;
    }

    void ResetOrders()
    {
        HideOrders();
        orderBusy = false;
        pendingOrder = null;
        orderQuantities.Clear();
        orderProducts = [];
        OrderProductPicker.ItemsSource = null;
        OrderStatusText.Text = "";
        UpdateOrderCart();
    }

    static string OrderMoney(decimal price) => $"{price.ToString("N2", LocalCulture)} RSD";

    sealed record OrderProductChoice(ClientOrderProduct Product)
    {
        public string Label => $"{Product.Name} · {OrderMoney(Product.Price)}";
    }

    sealed record OrderCartLine(ClientOrderProduct Product, int Quantity)
    {
        public Guid ProductId => Product.Id;
        public string Label => $"{Product.Name} · {OrderMoney(Product.Price * Quantity)}";
        public string DecreaseLabel => $"Smanji količinu: {Product.Name}";
        public string IncreaseLabel => $"Povećaj količinu: {Product.Name}";
    }
}
