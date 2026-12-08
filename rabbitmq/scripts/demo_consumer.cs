#:package RabbitMQ.Client@7.*

using System.Diagnostics;
using System.Globalization;
using System.Text;
using RabbitMQ.Client;
using RabbitMQ.Client.Events;

CultureInfo.DefaultThreadCurrentCulture = CultureInfo.InvariantCulture;

var port = args.Length > 0 ? int.Parse(args[0]) : 5673;
var limit = args.Length > 1 ? int.Parse(args[1]) : 0;
var delayMs = args.Length > 2 ? int.Parse(args[2]) : 0;

var factory = new ConnectionFactory
{
    HostName = "127.0.0.1",
    Port = port,
    UserName = Environment.GetEnvironmentVariable("RABBITMQ_USER") ?? "labadmin",
    Password = Environment.GetEnvironmentVariable("RABBITMQ_PASS") ?? "labpass17",
    AutomaticRecoveryEnabled = false,
};

await using var connection = await factory.CreateConnectionAsync();
await using var channel = await connection.CreateChannelAsync(
    new CreateChannelOptions(
        publisherConfirmationsEnabled: false,
        publisherConfirmationTrackingEnabled: false,
        consumerDispatchConcurrency: 1));

await channel.QueueDeclareAsync(
    "orders.q",
    durable: true,
    exclusive: false,
    autoDelete: false,
    arguments: new Dictionary<string, object?> { ["x-queue-type"] = "quorum" });

await channel.BasicQosAsync(prefetchSize: 0, prefetchCount: 100, global: false);

var received = 0;
var finished = new TaskCompletionSource();
var started = Stopwatch.StartNew();
Console.CancelKeyPress += (_, _) => finished.TrySetResult();

var consumer = new AsyncEventingBasicConsumer(channel);
consumer.ReceivedAsync += async (_, message) =>
{
    received++;
    var text = Encoding.UTF8.GetString(message.Body.Span);

    if (received <= 5 || received % 100 == 0)
    {
        Console.WriteLine($"[+{started.Elapsed.TotalSeconds,7:F2}s] received {received}: {text[..Math.Min(100, text.Length)]}");
    }

    if (delayMs > 0)
    {
        await Task.Delay(delayMs);
    }

    try
    {
        await channel.BasicAckAsync(message.DeliveryTag, multiple: false);
    }
    catch (Exception ex)
    {
        Console.Error.WriteLine(ex);
        Environment.Exit(1);
    }

    if (limit > 0 && received >= limit)
    {
        finished.TrySetResult();
    }
};

await channel.BasicConsumeAsync("orders.q", autoAck: false, consumer: consumer);
Console.WriteLine($"consuming orders.q on port {port}, delay {delayMs} ms");

await finished.Task;
Console.WriteLine($"CONSUMED {received}");
