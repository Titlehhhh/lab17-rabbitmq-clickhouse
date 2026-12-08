#:package RabbitMQ.Client@7.*

using System.Globalization;
using System.Text;
using RabbitMQ.Client;

var port = args.Length > 0 ? int.Parse(args[0]) : 5672;
var count = args.Length > 1 ? int.Parse(args[1]) : 1000;

var factory = new ConnectionFactory
{
    HostName = "127.0.0.1",
    Port = port,
    UserName = Environment.GetEnvironmentVariable("RABBITMQ_USER") ?? "labadmin",
    Password = Environment.GetEnvironmentVariable("RABBITMQ_PASS") ?? "labpass17",
};

await using var connection = await factory.CreateConnectionAsync();
await using var channel = await connection.CreateChannelAsync(
    new CreateChannelOptions(
        publisherConfirmationsEnabled: true,
        publisherConfirmationTrackingEnabled: true));

await channel.ExchangeDeclareAsync("orders", ExchangeType.Direct, durable: true);
await channel.QueueDeclareAsync(
    "orders.q",
    durable: true,
    exclusive: false,
    autoDelete: false,
    arguments: new Dictionary<string, object?> { ["x-queue-type"] = "quorum" });
await channel.QueueBindAsync("orders.q", "orders", "order.created");

var step = Math.Min(1000, count);
for (var i = 0; i < count; i++)
{
    var ts = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
    var json = $"{{\"order_id\": {i}, \"amount\": {(i % 100) + 1}, \"ts\": {ts.ToString(CultureInfo.InvariantCulture)}}}";
    var body = Encoding.UTF8.GetBytes(json);

    var properties = new BasicProperties
    {
        Persistent = true,
        ContentType = "application/json",
    };

    await channel.BasicPublishAsync("orders", "order.created", mandatory: false, basicProperties: properties, body: body);

    if ((i + 1) % step == 0)
    {
        Console.WriteLine($"confirmed {i + 1}/{count}");
    }
}

Console.WriteLine($"PUBLISHED {count}");
