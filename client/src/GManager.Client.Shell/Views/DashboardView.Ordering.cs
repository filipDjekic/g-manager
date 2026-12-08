using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using GManager.Client.Domain;

namespace GManager.Client.Shell.Views;

public partial class DashboardView
{
    const int MaxOrderLines = 100;
    const int MaxOrderQuantity = 999;
    readonly ObservableCollection<OrderCartLine> cartLines = [];
    ICollectionView? productView;
    OrderProductChoice? productBeforeSearch;
    string productSearch = "";
    LocalRequest? pendingOrder;
    bool orderBusy, productsLoaded;
    int orderGeneration;

    public Func<LocalRequest, Task<LocalResponse>>? OrderRequestAsync { get; set; }

    async Task OpenOrdersPage()
    {
        orderHistoryTimer.Start();
        if (!productsLoaded)
        {
            if (OrderHistoryMessage.Text.Length == 0 && historyRows.Count == 0)
                SetOrderMessage(OrderHistoryMessage, "Učitavanje narudžbina…");
            await LoadOrderProducts();
        }
        await RefreshOrderHistory(showLoading: true);
    }

    async void ReloadOrderProducts_Click(object sender, RoutedEventArgs e) => await LoadOrderProducts();

    async Task LoadOrderProducts()
    {
        if (!CanEditCart || OrderRequestAsync is not { } send || sessionId is not Guid currentSession) return;
        int generation = orderGeneration;
        Guid? currentProduct = (OrderProductPicker.SelectedItem as OrderProductChoice)?.Product.Id;
        orderBusy = true;
        SetOrderMessage(OrderStatusText, "Učitavanje ponude…");
        UpdateOrderControls();
        try
        {
            var response = await send(new("order-products", Guid.NewGuid().ToString("D"), SessionId: currentSession));
            if (orderGeneration != generation) return;
            if (!response.Success || response.OrderProducts is not { } products)
            {
                SetOrderMessage(OrderStatusText, response.Error ?? "Ponuda trenutno nije dostupna.", "Danger");
                return;
            }

            OrderProductPicker.IsDropDownOpen = false;
            var choices = products.Select(product => new OrderProductChoice(product)).ToArray();
            productView = CollectionViewSource.GetDefaultView(choices);
            productView.Filter = item => item is OrderProductChoice choice && LocalCulture.CompareInfo.IndexOf(
                choice.Product.Name, productSearch, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0;
            OrderProductPicker.ItemsSource = productView;
            OrderProductPicker.SelectedItem = choices.FirstOrDefault(choice => choice.Product.Id == currentProduct)
                ?? choices.FirstOrDefault();
            productsLoaded = true;

            var available = products.ToDictionary(product => product.Id);
            bool removed = false, repriced = false;
            for (int index = cartLines.Count - 1; index >= 0; index--)
            {
                var line = cartLines[index];
                if (available.TryGetValue(line.Product.Id, out var product))
                {
                    repriced |= line.Product.Price != product.Price;
                    line.UpdateProduct(product);
                }
                else
                {
                    cartLines.RemoveAt(index);
                    removed = true;
                }
            }
            string message = removed && repriced ? "Nedostupni proizvodi su uklonjeni, a cene u korpi su ažurirane."
                : removed ? "Nedostupni proizvodi su uklonjeni iz korpe."
                : repriced ? "Cene proizvoda u korpi su ažurirane."
                : products.Count == 0 ? "Trenutno nema dostupnih proizvoda." : "";
            SetOrderMessage(OrderStatusText, message, removed || repriced ? "Warning" : "MutedText");
        }
        catch (Exception ex) when (IsOrderRequestFailure(ex))
        {
            if (orderGeneration == generation)
                SetOrderMessage(OrderStatusText, "Ponudu nije moguće učitati. Pokušajte ponovo.", "Danger");
        }
        finally
        {
            if (orderGeneration == generation)
            {
                orderBusy = false;
                UpdateOrderCart();
            }
        }
    }

    async void SubmitOrder_Click(object sender, RoutedEventArgs e)
    {
        if (!CanInteract || orderBusy || cartLines.Count == 0 || sessionId is not Guid currentSession
            || OrderRequestAsync is not { } send) return;
        int generation = orderGeneration;
        var request = pendingOrder ?? new LocalRequest("order", Guid.NewGuid().ToString("D"), SessionId: currentSession,
            OrderItems: cartLines.Select(line => new ClientOrderItem(line.Product.Id, line.Quantity)).ToArray(),
            ExpectedOrderTotal: CartTotal());
        pendingOrder = request;
        orderBusy = true;
        OrderProductPicker.IsDropDownOpen = false;
        SetOrderMessage(OrderStatusText, "Slanje narudžbine…");
        UpdateOrderControls();
        try
        {
            var response = await send(request);
            if (orderGeneration != generation) return;
            if (!response.Success || response.OrderReceipt is not { } receipt)
            {
                if (!response.Success && !response.OrderOutcomeUnknown) pendingOrder = null;
                SetOrderMessage(OrderStatusText, response.Error ?? "Ishod narudžbine nije potvrđen. Ponovite istu narudžbinu.", "Danger");
                return;
            }

            pendingOrder = null;
            cartLines.Clear();
            var items = request.OrderItems!;
            string number = OrderNumber(receipt.Id);
            SetOrderMessage(OrderStatusText, $"Narudžbina {number} je primljena.", "Connected");
            Notify($"Narudžbina {number} je primljena · Stavke: {items.Count} · Količina: {items.Sum(item => item.Quantity)} · Ukupno: {OrderMoney(receipt.TotalPrice)}.");
            ShowNewOrderInHistory();
        }
        catch (Exception ex) when (IsOrderRequestFailure(ex))
        {
            if (orderGeneration == generation)
                SetOrderMessage(OrderStatusText, "Ishod narudžbine nije potvrđen. Ponovite istu narudžbinu.", "Danger");
        }
        finally
        {
            if (orderGeneration == generation)
            {
                orderBusy = false;
                UpdateOrderCart();
            }
        }
    }

    void OrderProductPicker_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (SubmitOrder is not null) UpdateOrderControls();
    }

    void OrderProductPicker_DropDownOpened(object sender, EventArgs e)
    {
        if (OrderProductPicker.Template?.FindName("ProductSearch", OrderProductPicker) is not TextBox searchBox) return;
        productBeforeSearch = OrderProductPicker.SelectedItem as OrderProductChoice;
        searchBox.Text = "";
        searchBox.TextChanged += ProductSearch_TextChanged;
        searchBox.PreviewKeyDown += ProductSearch_PreviewKeyDown;
        Dispatcher.InvokeAsync(() =>
        {
            if (OrderProductPicker.IsDropDownOpen) searchBox.Focus();
        }, DispatcherPriority.Input);
    }

    void OrderProductPicker_DropDownClosed(object sender, EventArgs e)
    {
        if (OrderProductPicker.Template?.FindName("ProductSearch", OrderProductPicker) is TextBox searchBox)
        {
            searchBox.TextChanged -= ProductSearch_TextChanged;
            searchBox.PreviewKeyDown -= ProductSearch_PreviewKeyDown;
            searchBox.Clear();
        }
        var selection = OrderProductPicker.SelectedItem ?? productBeforeSearch;
        productBeforeSearch = null;
        productSearch = "";
        productView?.Refresh();
        OrderProductPicker.SelectedItem = selection;
    }

    void ProductSearch_TextChanged(object sender, TextChangedEventArgs e)
    {
        productSearch = ((TextBox)sender).Text.Trim();
        productView?.Refresh();
    }

    void ProductSearch_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Down && OrderProductPicker.ItemContainerGenerator.ContainerFromIndex(0) is ComboBoxItem item)
        {
            item.Focus();
            e.Handled = true;
        }
        else if (e.Key == Key.Enter && OrderProductPicker.Items.Count > 0)
        {
            OrderProductPicker.SelectedIndex = 0;
            OrderProductPicker.IsDropDownOpen = false;
            e.Handled = true;
        }
        else if (e.Key == Key.Escape)
        {
            OrderProductPicker.IsDropDownOpen = false;
            e.Handled = true;
        }
    }

    void AddOrderProduct_Click(object sender, RoutedEventArgs e)
    {
        if (!CanEditCart || OrderProductPicker.SelectedItem is not OrderProductChoice choice) return;
        var line = cartLines.FirstOrDefault(item => item.Product.Id == choice.Product.Id);
        if (line is not null) ChangeOrderQuantity(line, 1);
        else if (cartLines.Count < MaxOrderLines)
        {
            cartLines.Add(new(choice.Product));
            OrderCartChanged();
        }
    }

    void DecreaseOrderItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: OrderCartLine line }) ChangeOrderQuantity(line, -1);
    }

    void IncreaseOrderItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: OrderCartLine line }) ChangeOrderQuantity(line, 1);
    }

    void RemoveOrderItem_Click(object sender, RoutedEventArgs e)
    {
        if (CanEditCart && sender is Button { DataContext: OrderCartLine line } && cartLines.Remove(line)) OrderCartChanged();
    }

    void ClearOrderCart_Click(object sender, RoutedEventArgs e)
    {
        if (!CanEditCart) return;
        cartLines.Clear();
        OrderCartChanged();
    }

    void ChangeOrderQuantity(OrderCartLine line, int delta)
    {
        if (!CanEditCart || line.Quantity + delta > MaxOrderQuantity) return;
        if (line.Quantity + delta == 0) cartLines.Remove(line);
        else line.ChangeQuantity(delta);
        OrderCartChanged();
    }

    void OrderCartChanged()
    {
        SetOrderMessage(OrderStatusText, "");
        UpdateOrderCart();
    }

    void UpdateOrderCart()
    {
        OrderCart.ItemsSource ??= cartLines;
        OrderCartEmpty.Visibility = cartLines.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        OrderCartCount.Text = OrderItemCount(cartLines.Count);
        OrderTotal.Text = OrderMoney(CartTotal());
        UpdateOrderControls();
    }

    bool CanEditCart => CanInteract && !orderBusy && pendingOrder is null;
    decimal CartTotal() => cartLines.Sum(line => line.Product.Price * line.Quantity);

    void UpdateOrderControls()
    {
        bool editable = CanEditCart;
        OrderProductPicker.IsEnabled = OrderCart.IsEnabled = ReloadOrderProducts.IsEnabled = editable;
        ClearOrderCart.IsEnabled = editable && cartLines.Count > 0;
        var selected = (OrderProductPicker.SelectedItem as OrderProductChoice)?.Product;
        var line = cartLines.FirstOrDefault(item => item.Product.Id == selected?.Id);
        AddOrderProduct.IsEnabled = editable && selected is not null && (line?.CanIncrease ?? (cartLines.Count < MaxOrderLines));
        SubmitOrder.IsEnabled = CanInteract && !orderBusy && cartLines.Count > 0;
        SubmitOrderLabel.Text = orderBusy && pendingOrder is not null ? "Slanje…"
            : pendingOrder is null ? "Potvrdi narudžbinu" : "Ponovi istu narudžbinu";
        AutomationProperties.SetName(SubmitOrder, SubmitOrderLabel.Text);
    }

    void ResetOrders()
    {
        orderGeneration++;
        orderBusy = productsLoaded = false;
        pendingOrder = null;
        OrderProductPicker.IsDropDownOpen = false;
        productView = null;
        productSearch = "";
        OrderProductPicker.ItemsSource = null;
        cartLines.Clear();
        SetOrderMessage(OrderStatusText, "");
        UpdateOrderCart();
        ResetOrderHistory();
        OrdersPage.ScrollToTop();
    }

    void OrderColumns_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        bool wide = e.NewSize.Width >= 820;
        OrderLeftColumn.Width = new GridLength(wide ? 53 : 1, GridUnitType.Star);
        OrderColumnGap.Width = new GridLength(wide ? 18 : 0);
        OrderRightColumn.Width = wide ? new GridLength(47, GridUnitType.Star) : new GridLength(0);
        Grid.SetColumn(OrderHistoryPanel, wide ? 2 : 0);
        Grid.SetRow(OrderHistoryPanel, wide ? 0 : 1);
        OrderHistoryPanel.Margin = wide ? new Thickness(0) : new Thickness(0, 18, 0, 0);
    }

    void OrderPurchase_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        bool wide = e.NewSize.Width >= 335;
        OrderAddColumn.Width = wide ? GridLength.Auto : new GridLength(0);
        Grid.SetColumn(AddOrderProduct, wide ? 1 : 0);
        Grid.SetRow(AddOrderProduct, wide ? 0 : 1);
        AddOrderProduct.Margin = wide ? new Thickness(8, 0, 0, 0) : new Thickness(0, 8, 0, 0);
    }

    void OrderProductImage_ImageFailed(object sender, ExceptionRoutedEventArgs e) =>
        ((Image)sender).SetCurrentValue(Image.SourceProperty, null);

    void SetOrderMessage(TextBlock target, string message, string brush = "MutedText")
    {
        target.Text = message;
        target.Foreground = (Brush)FindResource(brush);
        target.Visibility = message.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    static bool IsOrderRequestFailure(Exception exception) => exception is IOException or TimeoutException
        or OperationCanceledException or UnauthorizedAccessException or InvalidOperationException or JsonException;

    static string OrderNumber(Guid id) => $"#{id.ToString("D")[..8]}";
    static string OrderMoney(decimal price) => $"{price.ToString("N2", LocalCulture)} RSD";
    static string OrderItemCount(int count)
    {
        string noun = count % 100 is >= 11 and <= 14 ? "stavki" : (count % 10) switch
        {
            1 => "stavka",
            2 or 3 or 4 => "stavke",
            _ => "stavki"
        };
        return $"{count} {noun}";
    }

    sealed record OrderProductChoice(ClientOrderProduct Product)
    {
        public string Price => OrderMoney(Product.Price);
        public string Label => $"{Product.Name} · {Price}";
    }

    sealed class OrderCartLine(ClientOrderProduct product) : INotifyPropertyChanged
    {
        public ClientOrderProduct Product { get; private set; } = product;
        public int Quantity { get; private set; } = 1;
        public bool CanIncrease => Quantity < MaxOrderQuantity;
        public string UnitPrice => OrderMoney(Product.Price);
        public string Total => OrderMoney(Product.Price * Quantity);
        public string DecreaseLabel => $"Smanji količinu za {Product.Name}";
        public string IncreaseLabel => $"Povećaj količinu za {Product.Name}";
        public string RemoveLabel => $"Ukloni {Product.Name} iz korpe";
        public event PropertyChangedEventHandler? PropertyChanged;

        public void ChangeQuantity(int delta)
        {
            Quantity += delta;
            PropertyChanged?.Invoke(this, new(null));
        }

        public void UpdateProduct(ClientOrderProduct updated)
        {
            if (Product == updated) return;
            Product = updated;
            PropertyChanged?.Invoke(this, new(null));
        }
    }
}
