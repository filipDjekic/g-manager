using System.Net;
using System.Net.Http.Json;
using GManager.Client.Domain;
using GManager.Client.Protocol;
using Xunit;

namespace GManager.Client.Tests;

public sealed class MachineOrderProtocolTests
{
    [Fact]
    public async Task HistoryUsesTheMachineSessionAndDeserializesThePagedOrderDetails()
    {
        var session = Guid.NewGuid();
        var order = Guid.NewGuid();
        using var handler = new OrderHandler(request =>
        {
            var uri = request.RequestUri ?? throw new InvalidOperationException("Missing request URI");
            Assert.Equal(HttpMethod.Get, request.Method);
            Assert.Equal("/api/v1/machine/orders", uri.AbsolutePath);
            Assert.Equal($"?sessionId={session}&page=1&size=8&status=CREATED,READY", uri.Query);
            Assert.Equal("Bearer", request.Headers.Authorization?.Scheme);
            Assert.Equal("test-machine", request.Headers.Authorization?.Parameter);
            return new(HttpStatusCode.OK)
            {
                Content = JsonContent.Create(new
                {
                    page = 1, totalPages = 2, totalElements = 9,
                    content = new[] { new
                    {
                        id = order, status = "READY", createdAt = DateTimeOffset.UtcNow, totalPrice = 200m,
                        items = new[] { new { productId = Guid.NewGuid(), productName = "Čaj", quantity = 2, unitPrice = 100m, lineTotal = 200m } }
                    } }
                })
            };
        });
        using var http = new HttpClient(handler) { BaseAddress = new Uri("https://isolated.example.test/") };
        var protocol = new MachineProtocolClient(http);

        var result = await protocol.OrderHistoryAsync("test-machine", session,
            new(1, 8, [ClientOrderStatus.CREATED, ClientOrderStatus.READY]), TestContext.Current.CancellationToken);

        var entry = Assert.Single(result.Content);
        Assert.Equal(2, result.TotalPages);
        Assert.Equal(order, entry.Id);
        Assert.Equal(ClientOrderStatus.READY, entry.Status);
        Assert.Equal("Čaj", Assert.Single(entry.Items).ProductName);
        Assert.Equal(200m, entry.TotalPrice);
    }

    [Fact]
    public async Task ProductImagesUseOnlyPublicMediaOnTheConfiguredBackend()
    {
        var path = $"/api/v1/documents/{Guid.NewGuid()}/content?preview=true";
        ClientOrderProduct[] products =
        [
            new(Guid.NewGuid(), "Čaj", 100m, path),
            new(Guid.NewGuid(), "Voda", 150m, "https://elsewhere.example.test/media/product.png"),
            new(Guid.NewGuid(), "Sok", 200m, "/api/v1/orders"),
            new(Guid.NewGuid(), "Kafa", 250m)
        ];
        using var handler = new OrderHandler(_ => new(HttpStatusCode.OK) { Content = JsonContent.Create(products) });
        using var http = new HttpClient(handler) { BaseAddress = new Uri("https://isolated.example.test/") };

        var result = await new MachineProtocolClient(http).OrderProductsAsync("test-machine", Guid.NewGuid(),
            TestContext.Current.CancellationToken);

        Assert.Equal(new Uri(http.BaseAddress!, path).AbsoluteUri, result[0].ImageUrl);
        Assert.All(result.Skip(1), product => Assert.Null(product.ImageUrl));
    }

    sealed class OrderHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
            => Task.FromResult(respond(request));
    }
}
