using Amazon.S3;
using Amazon.SQS;

var host = Host.CreateDefaultBuilder(args)
    .ConfigureServices((context, services) =>
    {
        services.AddAWSService<IAmazonSQS>();
        services.AddAWSService<IAmazonS3>();
        services.AddHostedService<CsvIngestWorker>();
    })
    .Build();

await host.RunAsync();