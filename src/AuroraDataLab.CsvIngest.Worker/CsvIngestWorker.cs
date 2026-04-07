using Amazon.S3;
using Amazon.S3.Model;
using Amazon.SQS;
using Amazon.SQS.Model;
using System.Text;
using System.Text.Json;

public class CsvIngestWorker : BackgroundService
{
    private readonly ILogger<CsvIngestWorker> _log;
    private readonly IAmazonSQS _sqs;
    private readonly IAmazonS3 _s3;
    private readonly string _queueUrl;
    private readonly string _bucketLanding;
    private readonly string _bucketProcessed;

    public CsvIngestWorker(ILogger<CsvIngestWorker> log, IAmazonSQS sqs, IAmazonS3 s3, IConfiguration cfg)
    {
        _log = log;
        _sqs = sqs;
        _s3 = s3;
        _queueUrl = cfg["SQS_URL"] ?? throw new Exception("SQS_URL missing");
        _bucketLanding = cfg["BUCKET_LANDING"] ?? throw new Exception("BUCKET_LANDING missing");
        _bucketProcessed = cfg["BUCKET_PROCESSED"] ?? throw new Exception("BUCKET_PROCESSED missing");
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        _log.LogInformation("CsvIngestWorker started");
        while (!stoppingToken.IsCancellationRequested)
        {
            var resp = await _sqs.ReceiveMessageAsync(new ReceiveMessageRequest
            {
                QueueUrl = _queueUrl,
                MaxNumberOfMessages = 1,
                WaitTimeSeconds = 10,
                VisibilityTimeout = 120
            }, stoppingToken);

            if (resp.Messages.Count == 0)
            {
                await Task.Delay(2000, stoppingToken);
                continue;
            }

            var msg = resp.Messages[0];
            try
            {
                // extrair payload (mensagem pode vir envelopada pelo SNS)
                var payload = msg.Body;
                try
                {
                    using var doc = JsonDocument.Parse(payload);
                    if (doc.RootElement.TryGetProperty("Message", out var inner))
                        payload = inner.GetString() ?? payload;
                }
                catch { }

                var json = JsonDocument.Parse(payload);
                var bucket = json.RootElement.GetProperty("bucket").GetString();
                var key = json.RootElement.GetProperty("key").GetString();

                _log.LogInformation("Processing s3://{bucket}/{key}", bucket, key);

                // baixar objeto
                using var get = await _s3.GetObjectAsync(bucket, key, stoppingToken);
                using var sr = new StreamReader(get.ResponseStream);
                var content = await sr.ReadToEndAsync();

                // processamento simples (ex.: contar linhas)
                var lines = content.Split('\n', StringSplitOptions.RemoveEmptyEntries).Length;
                var processedKey = key.Replace("uploads/", "processed/") + ".meta.txt";
                var processedContent = $"original_key={key}\nlines={lines}\nprocessed_at={DateTime.UtcNow:o}";

                using var ms = new MemoryStream(Encoding.UTF8.GetBytes(processedContent));
                var putReq = new PutObjectRequest
                {
                    BucketName = _bucketProcessed,
                    Key = processedKey,
                    InputStream = ms
                };
                await _s3.PutObjectAsync(putReq, stoppingToken);

                // delete message (somente após sucesso)
                await _sqs.DeleteMessageAsync(_queueUrl, msg.ReceiptHandle, stoppingToken);
                _log.LogInformation("Processed and stored at s3://{bucket}/{processedKey}", _bucketProcessed, processedKey);
            }
            catch (Exception ex)
            {
                _log.LogError(ex, "Error processing message; leaving it in the queue for retry");
                // opcional: ChangeMessageVisibility para atrasar retry, ou enviar para DLQ se exceder tentativas
            }
        }
    }
}